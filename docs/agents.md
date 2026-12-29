# Building on Publr: a guide for agents

You are working in a Publr project for someone. This guide is built into the Publr release
the site runs (`publr agents` prints it), so it describes exactly the Publr in front of
you. Start with its first section, Start (`publr agents start` prints only that); read the
rest as the task needs it: `publr find` names the part, `publr agents topics` lists them
all, and `publr agents <topic>` prints one (`publr agents selling`).

## Start

A site is a folder: `data/publr.db` holds its content and accounts, `apps/<name>/` its
pages (`.publr` templates), `plugins/<name>/` code of your own. `publr start` runs it in the
background; from then on every `publr` command in the folder goes to it at once.

1. **Ask first.** Before you build, ask your person what the site is for, what it must do
   (sell, take bookings, send mail?) and, when the command said the site has no admin of
   theirs yet, the email they sign in with. Write what the visitor and the admin will see
   in `.publr/plan.md` and agree it.
2. **Make a branch:** `publr branch create --name "<what you build>"`. Give your person its
   preview link (`address`) at once: it shows your work as you go. On a site on this
   computer the site's own address and its admin show the branch from then on, until it is
   merged or discarded; nothing to do for it. Write files in its folder (`publr branch
   locate --name <name>`), run commands with `--env <name>` first. When your person cannot
   open this computer (a server, a machine over SSH, a hosted agent), run `publr deploy`
   instead (`publr find "no screen"` says how); never a tunnel.
3. **Core first.** The website starter already has `pages`, for the site's pages. Content
   types (`publr content_type create`), settings, media and prices (`money` fields) need no
   plugin. Install any other plugin only when the request names what it does (selling,
   bookings, sending mail, several languages); tell your person each one and why.
4. **Work outside, hand Publr the result.** Do the work you can outside Publr with your own
   tools: download files, scrape, convert, clean and shape the data, in a folder of your
   own. Hand Publr the finished result through the `publr` command: `publr seed --file` for
   records, the media folder (`data/media`) and `media sync` for files. Publr stores, checks
   and serves; it is not your downloader or your script runner.
5. **Show something first.** On a large import (a shop moved in, a catalogue): import a
   handful first, build the product page and the listing on the branch, give your person
   the preview, then load the rest.
6. **Look at it:** `publr --env <name> screenshot /<path>` and open the PNG; `publr --env
   <name> errors list` for a page that failed.
7. **Finish:** `publr --env <name> done "<what you built, one or two lines>"` and end your
   last message with what it prints, as it is. Never write the links yourself.

Anything else: `publr find "<what you want to do, in English>"` answers the commands and
the parts of this guide that fit; `publr agents topics` lists its topics, `publr agents
<topic>` prints one, `publr agents` the whole guide.

## The project

Every `publr` in this guide is the `publr` command (`brew install publr-org/tap/publr` or
`curl -fsSL https://publr.dev/install.sh | sh`), run in the site's folder. There it hands
every command of Publr's own to the release the site pins in its `publr.zon`, so what this
guide says is what answers. A project (a site) is the folder Publr runs in:

```
data/publr.db                       the database: content, users, installed plugins
plugins/<name>/main.zig             the source of each plugin you write
apps/<name>/                        each app: what people use at an address (see Pages); the
                                    project's own `apps/` is read when it has one
```

A **plugin** is what is done: operations, and the content types and records that need code
of their own. An **app** is what people use at an address: a website, a shop, or a whole
product with its own sign-in, dashboards and forms for its users, separate from Publr's
admin. An app that needs logic of its own brings a plugin for it.

- **A site's own content types.** `publr content_type create --definition '<json>'` makes
  one, with its fields (`publr content_type create --help` shows the definition);
  `content_type add_field --type <handle> --field '<json>' [--after_field <field>]` adds one later,
  the rest kept. People edit its records in the admin and pages read them. No plugin and no code for that: a
  plugin declares a type (`publr.record.define`) only when code comes with it (operations
  on it, hooks, rules beyond its fields' validation). Pick each field's kind: a price is
  `money`, a picture `media`, a link to another record `reference`, a date and time
  `datetime`; categories and tags are a taxonomy (`publr taxonomy create`).
  Find: new content type, add a type, model content, store products, fields, price field,
  photo field, settings type
- **Currencies.** A `money` field takes any ISO 4217 code, and core writes every amount
  as CLDR writes it in the site's language (`1234,56 zł`, `$12.00`, `PLN 12.00`): prices on a
  page need no plugin. Amounts are minor units: `{ "PLN": 12300 }` is 123,00 zł. A shop's
  currency, the one it charges in, is set on `orders` (Shop settings › Currency), which
  comes with selling. The `currencies` plugin only shows visitors prices in their own
  currency as estimates; install it only when your person asks for that.
  Find: currency, currencies, site currencies, shop currency, set currencies, main currency,
  default currency, sell in euros, dollars, zloty, pounds, prices in, multi currency
- **One language.** A site in one language, English or not, needs no plugin and no setting:
  write its content in that language. The admin's own language is separate (a language
  pack, `language_publr_pl`). The `languages` plugin is only for a site in several languages.
  Find: site language, polish site, site in polish, one language, change site language,
  content language, language of the site, set language
- **Records from a file.** Many records at once (a catalogue, a shop moved in, another
  system's export): shape them with your own tools into one file, a JSON array of documents
  or one document a line, each as `record create` takes it, then `publr --env <name> seed
  --type <type> --file <path> --publish`. It sends them 200 at a time (fewer when they are
  large) as `record create_many`, each batch all or nothing; a refused one stops it, naming
  the document. Never pass many documents on the command line yourself: a long command
  passes the system's limit. A reference holds its record's id: seed the records it points
  at first (`record list --type <type>` reads their ids). Seed a handful first and look at
  the pages before the rest.
  Find: import products from a file, import records, bulk import, many records at once,
  migrate a shop, move a shop, migrate a site, load a catalogue, seed, csv, json file,
  export from another shop

`publr start` runs the site and the admin in the background (`publr open` opens the admin,
signed in; `publr ls` says where each site answers). While it runs, every other `publr`
command is sent to it and takes effect at once: you never restart it. While a host moves the
site to a newer release, its pages go on and nothing is written for a moment: a command says
it waits, then goes on by itself; a call to the API that writes answers `503` with
`Publr-Held: 1`, nothing of it done, so send the same one again.
`publr --help` lists Publr's own commands; installed plugins bring namespaces of their own
(`publr plugin list` names the plugins). `publr <namespace> --help` lists a
namespace's commands, either kind, and `publr <namespace> <verb> --help` explains one.
To find the command for a task, run `publr find "<what you want to do>"` first: the five
commands and guide entries that fit best, the installed plugins' included, as JSON. It
matches English words only: describe the task in English, translating your person's words.
Answers that change a type carry `hints`: a field another API probably fits better (a
`category` text field is a taxonomy's). They are notes; the change was made as asked.
From an agent, every command runs as the site's agent device: on this computer the `publr`
command makes it the first time, for the site's first administrator, and you have what they
have, less what waits for them (below). `--as-admin` and `--as <email>` are your person's,
never an agent's: under an agent `publr` refuses them. To see what a visitor sees, read the
page itself (`curl`).

A **new project is a new site**, never part of this one. When your person asks, in this
site's folder, for what sounds like another project (another business, "a new site for…",
a shop when this site is a portfolio), ask them first whether it is a new site or part of
this one. A new one is `publr new <name> --for "<their words>"` (in its own folder, never
inside this one); `--like <this site>` starts it with this site's apps, design system and
plugins, and no content.

## Every session is a branch

You never change the live site. On every site, one on this computer included, a session
starts by making a branch, a copy of the site to build in, works only there, and ends by
giving your person the branch's review link: they see what changed, and merge it in one
click or not. Visitors see none of it until they do.

```sh
publr branch create --name "Recipes section"   # answers name, address, review
publr branch locate --name recipes-section     # answers its folder
publr --env recipes-section record list --type post
publr --env recipes-section plugin build --name recipes
publr open http://admin.shop.localhost/admin/merge/recipes-section/approve
```

- Name the branch after what your person asked. `create` answers its slug (`name`), its
  preview (`address`, the site as it will be) and its `review`.
- **Give your person the preview link at once**, in your first message after `create`, not
  only at the end: it shows your work as you go, so they can watch it and stop or redirect
  you halfway.
- **On this computer the site's address shows your branch.** On a site served on this
  computer, `create` also makes the site's own address and its admin show the branch
  (`aliases` in its answer lists `address`): your person opens the site or its admin as
  always, and sees your work with a bar saying it is your session, "Not live", Review and
  Back to live site. What they change in that admin goes into your session and merges with
  it. The live site stays live: visitors get it, you never write it, and Back opens it.
  Merging or discarding the branch gives the address back (a newer session's branch takes
  it over); `publr branch unalias --alias address` gives it back by hand. A site served
  anywhere else (Publr Cloud, a server) never does this: there the preview link is how
  your person watches.
- **Files** live in the branch's folder (`folder` in `branch locate`'s answer, under
  `data/branches/`): every `apps/`, `plugins/`, `tests/` and `publr.zon` this guide names is there,
  not in the site's own folder. Run commands from the site's folder, never from the
  branch's.
- **Commands** run in the branch with `--env <name>` (a leading `--branch <name>` is the
  same): `publr --env <name> <command>`, or after the command (`publr <command> --env <name>`).
  In it you may do anything, publishing included.
- **Undo your own work** in the branch: `record purge --id <id>` (and `media destroy`) removes
  for good what you made there that nobody else wrote since; `merge reset --units
  record:<id>` makes what you alone changed what it was when the branch was made. Anything
  someone else wrote too goes on your person's list for removal, or is refused (`NotOwnWork`).
  Find: undo, remove my records, clean up, reset my changes, purge what I made
- **Look at what you built** before you hand it over: `publr --env <name> screenshot
  /<path>` draws the page in Chrome, Chromium, Edge or Brave on this computer and prints the
  PNG's path; open the file. `--width 390` is a phone's, `--full` the whole page, `--dark` its
  dark look, `--out <file.png>` where it goes (else each shot of a page at one width
  replaces the last). On a site on this computer only.
  Find: screenshot, see the page, look at the design, check how it looks, picture of the page
- **Done:** run `publr --env <name> done "<what you built, one or two lines>"` and end your
  last message with what it prints, as it is: the preview, the `review` link and the admin.
  `publr open <review>` opens it in your person's browser, signed in; anyone signed
  in to the site's admin opens it too. Merged, the branch's work is live and the branch is
  gone; for the next task, make a new one.
- **What they said:** on the review page your person approves, asks for changes or
  comments, with words. `publr merge status --branch <name>` answers
  the verdict standing (`status`: `approved`, `needs_changes` or empty) and every review,
  oldest first, with what they wrote (`body`). Read it when they say they reviewed, and
  before you start again on a branch: work on what they asked, then end with the `review`
  link again. A verdict marked not `current` was about the branch before your newest change.
  To wait for their review instead of ending, add `--wait 600`: it answers once they say
  something, or after the seconds given ("nothing new").
  Find: review comments, what the reviewer said, changes requested, feedback on the branch,
  merge status
- **A copy of a site elsewhere** (a folder with `.publr/clone.json`, below) is already a
  branch and makes none: work in it, and `publr push` sends it up and answers its review
  link, which you end with.
- **No screen: your person cannot open this computer** (the site runs on a server, a
  machine over SSH or a hosted agent's computer), so `localhost` links are no use to them.
  Before you make a branch, run `publr deploy` in the site's folder: it prints a link your
  person opens, wherever they are, to approve this computer, then puts the site on Publr
  Cloud (free, at an address under `.publr.app`) and answers the site's address and admin.
  From then on the folder is a copy of that site (above): work in it, `publr push`, and end
  with the review link it prints. Never open a tunnel (cloudflared, ngrok) to show the site:
  it puts the site and its admin on the internet.
  Find: no screen, server, ssh, remote machine, hosted agent, show the site to my person,
  share a link, open it elsewhere, tunnel, cloudflared, localhost not reachable

## Core first, then Publr's marketplace

Core first. The website starter already has `pages`, for the site's pages. Content types,
settings, media and prices need no plugin. Install any other plugin only when the request
names what it does (selling, bookings, sending mail, several
languages or currencies), never because it may be needed later. Tell your person each one
you install and why, in their words.

The marketplace is for what the request needs and a plugin gives: do not rebuild it. Before
you build such a feature (a shop, bookings, a newsletter), ask Publr's marketplace whether
plugins give it already. It decides on its side which of its plugins what your person
asked needs, and answers them best first, leaving out those installed:

```sh
publr plugin find --request "A shop with tea in several sizes, and orders I can manage"
publr job answer --id <asked>        # again until it is no longer `waiting`
publr plugin install --name checkout # with what it requires: orders
publr job answer --id <asked>        # `done` once they run
```

Both are an administrator's: your agent device runs them as your person.
`find` offers only plugins this Publr runs, and `install` takes the newest version that runs
here; `--version 0.2.3` installs an earlier one, as the marketplace keeps every version. A
plugin installed already keeps its version. When `plugin list` answers `module_missing` for
one, it is listed but does not run: `plugin install --name <name>` fetches its module again,
and for one of the project's own `plugin build --name <name>` puts it back. `publr push`,
`pull` and `deploy` warn of each, and the merge review names them before anything goes live.

Both ask another server, so both answer at once with an id (`asked`) and do the work in
the background; `job answer` reads what landed. Each answer says what the plugin gives and
what it requires. When the marketplace cannot decide, the answer lists every plugin it
offers; pick from them by their summaries and scopes (a scope says what a plugin is not
for). Install the ones the request needs; their content types, admin sections and
operations are then yours to use. Build only what none of them gives: the pages that show
them, the fields and taxonomies a site adds, a plugin of your own for behaviour nobody
offers. High permissions a plugin asks for wait for your person under Settings › Plugins.

## Plugins

A feature is a **plugin**: a folder with a `main.zig` that registers operations (what can
be done) and records (what is stored). It runs in a sandbox and can only do what the
project's administrator allowed. Its words are its doc comments. This one is complete:

```zig
//! A guestbook visitors sign from the site.
//!
//! `guestbook sign` adds an entry, shown at once; anyone may call it from the site.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "guestbook",
    .version = "0.1.0",
};

/// Guestbook entry
///
/// What a visitor wrote.
pub const Entry = struct {
    /// Name
    name: []const u8,
    /// Message
    message: []const u8,
};

pub const Entries = publr.record.define(Entry, .{
    .name = "guestbook.entry",
    .public = true,
});

/// One rule of the guestbook.
pub const Rule = struct {
    /// Rule
    text: []const u8,
};

/// Guestbook page
///
/// What the guestbook's page says above the entries, edited in the admin.
pub const Intro = struct {
    /// Heading
    heading: []const u8,
    /// Welcome text
    welcome: []const u8 = "",
    /// Picture
    picture: ?[]const u8 = null,
    /// House rules
    rules: []const Rule = &.{},
};

pub const Page = publr.record.define(Intro, .{
    .name = "guestbook.page",
    .kind = .settings,
    .public = true,
    .fields = .{
        .heading = .{
            .validation = .{
                .min_len = 1,
                .max_len = 120,
            },
        },
        .welcome = .{
            .kind = "text",
        },
        .picture = .{
            .kind = "media",
        },
    },
});

pub const SignIn = struct {
    /// Who signs, 1 to 80 characters
    name: []const u8,
    /// What they write, 1 to 500 characters
    message: []const u8,
};

pub const SignOut = struct {
    /// The new entry's id
    id: []const u8,
};

/// Signs the guestbook.
///
/// Anyone may call it, from the site's pages too.
///
/// Example:
///   in: { "name": "Ada", "message": "Lovely site!" }
///   out: { "id": "3f9c1e0a5b7d2c4e6f8a9b0c" }
pub const Sign = publr.operation.define(SignIn, SignOut, .{
    .name = "sign",
    .kind = .write,
    .untrusted_callers = true,
    .validate = check,
    .run = sign,
});

fn check(in: SignIn, problems: *publr.Problems(SignIn)) void {
    if (in.name.len == 0 or in.name.len > 80) {
        problems.add(.name, "A name is 1 to 80 characters");
    }

    if (in.message.len == 0 or in.message.len > 500) {
        problems.add(.message, "A message is 1 to 500 characters");
    }
}

fn sign(ctx: *publr.Ctx, in: SignIn) publr.Error!SignOut {
    const id = try Entries.create(ctx, .{
        .name = in.name,
        .message = in.message,
    });

    return .{
        .id = id,
    };
}

pub const plugin = publr.plugin.define(manifest, .{
    .records = &.{ Entries, Page },
    .operations = &.{Sign},
});
```

In `plugins/guestbook/main.zig`, `publr plugin check --dir plugins/guestbook` checks it and
`publr plugin build --name guestbook` builds and installs it. `Entries` is content people
add to; `Page` is a settings set (`.kind = .settings`): one set of values, edited in the
admin under Settings and live once saved, with a text, a media and a repeater field (a list
of structs), read by pages as `Publr.build.settings('guestbook.page')`. A settings set is
never content: `getEntry` and `getCollection` refuse it.

- **One registration.** Everything the plugin brings goes in `publr.plugin.define`, last in
  `main.zig`. Options are struct fields, so a misspelt one fails the build. Write every use
  out (`.operations = &.{Sign}`); Publr never looks inside a file for a name.
- **Words are doc comments.** `main.zig`'s `//!` is the plugin's description (first line)
  and the text of its page under Settings › Plugins (the rest); its namespace's `--help` is
  made from the same words. An operation's `///` gives its description, details, `Fails:`
  and `Example:` (an `in:` and an `out:` line of JSON); every field of a record, an input
  and an output has a `///`. A missing one fails the build and says where it goes. A
  record's, taxonomy's or field group's first `///` line is its name, up to 50 characters;
  the lines after a blank one are its description, up to 500.
  Two more lines help agents find an operation: `Find: book a table, reservation` (words
  `publr find` matches it by), and `Hint: booking, reservation: tables are booked with
  this` (the field names it fits better, then what it says to whoever adds one: in
  `content_type create` answers and `plugin check` warnings).
- **Names.** An operation is `<plugin>.<verb>` (`guestbook.sign`): `.name` is the verb. A
  plugin cannot be named after one of Publr's own namespaces, or `app`. Never give one
  operation two names; if the admin needs different behaviour, that is a second
  operation.
- **Who may call.** Leave `.authorize` out and administrators, and roles an administrator
  granted the operation, may call it; with `.untrusted_callers = true`, anyone may. A
  ready answer narrows it: `publr.authorize.user_is_signed_in` (needs
  `.untrusted_callers = true`), `user_has_role(&.{"editor"})`, `plugin_calls` (only
  plugins' code). Or a function of yours, `fn (ctx: *publr.Ctx, in: In) bool`, reading
  `ctx.caller()`. `ctx.caller().from` says where a call came from: `.plugin` with the
  calling plugin's name for another plugin's code (`orders`), so a part only `orders` may
  ask checks that name.
- **A visitor's call narrows yours.** What your operation calls while it runs for someone
  (a visitor's `_actions` call, a hook on their write) gets the narrower of your plugin's
  permissions and that person's roles; your own records stay yours. So giving an account a
  type, which a visitor may not do, is `Denied` there: do it from queued work (a job, a
  `publr.on` hook), which runs as your plugin alone.
- **What a site calls.** `.untrusted_callers = true` lets anyone call it without
  credentials: an app's pages at `<mount>/_actions/app.<plugin>.<verb>` (an island posts
  JSON with `Publr-Request: 1`, a form posts its fields), and any script anywhere. Its
  input is untrusted: key data to the caller, answer with nothing of other people's.
  Through that address an administrator is a signed-in person like any other. An
  operation without it is reachable there too, by someone signed in its `.authorize` lets
  in. `ctx.caller().visitor` is the visitor's stable id, signed in or not: key carts and
  the like on it. `ctx.caller().account()` is the signed-in person's account (null for
  nobody): keep it in a `publr.Account` field. Never set cookies of your own.
- **Check in `.validate`.** `problems.add(.field, "reason")` for each problem; every one is
  told at once and the call is refused before `run`, answered 422 as
  `{ "error": "Invalid", "message", "problems": [ { "field", "message" } ] }`: every
  refusal takes that shape. A record checks its own data; check only what belongs to the
  call.
- **Rules live on the record.** A field's limits go in its `.validation` in
  `record.define`'s `.fields` (`.note = .{ .validation = .{ .max_len = 280 } }`, `.min`,
  `.max`), never in an operation and never only in words: every write checks them, the
  admin's editor included, and the admin shows them beside the field's help, so the help
  never repeats them. `.validation.hint` replaces that line (`"Up to {max_len} characters"`).
- **Refuse in your own words.** List the failure in `Fails:`
  (`- NotEnoughStock (409): fewer left than asked`) and
  `return ctx.fail(.NotEnoughStock, "Only {left} left", .{ .left = left })`: the name is
  what a form's redirect carries (`?error=NotEnoughStock`) and a page checks for, the
  message what an island or the CLI shows, in the caller's language. The write rolls
  back. Every name a `ctx.fail` uses is listed in its operation's `Fails:`, and every
  `Fails:` line is used: the build reports either.
- **Hooks.** `.hooks = &.{ ... }` lists them: `publr.before(Operation, run)` changes or
  refuses an operation's input inside its write; `publr.after(Target, run)` runs inside the
  write after an operation or an event, and may refuse, rolling it all back;
  `publr.on(Target, run)` runs from the queue once the write committed, may call out, and
  runs again when it fails; `publr.modify("name", run)` changes a mod's value. `after` on
  an operation takes `fn (ctx: *publr.Ctx, in: *In, out: *const Out) publr.Error!void`,
  `on` takes `fn (ctx: *publr.QueueCtx, payload: Payload) publr.Error!void` (an operation's
  payload is its answer). Each hook is asked for like a permission: the `///` above its
  function is required, and its first line is the reason the administrator reads. A hook
  without it fails the build.
- **Modify, do not copy.** How the admin names a record of yours (a variant as `Earl Grey,
  50 g`) is a modifier, `publr.modify("variant.title", title)` in `.hooks`, never a title
  copied into another field. Its function takes one value (`*publr.Title(Variant)`:
  `.record` typed, `.title` to change); its reads are batched for the whole list by Publr. A
  value of yours others may change goes through `ctx.mod("yourplugin.name", value)`. A
  modifier cannot write or call out. `publr mod list` lists every modifier.
  Core's own: `money.currencies` (`{ currencies }`) and `media.base` (`{ base }`, empty for
  the site's own address): a modifier that sets `base` to an origin serves every media
  address from there (a CDN), and nothing else.
- **Shared or per app.** An internal record is kept per project; a visitor's cart that
  belongs to one app says `.scope = .app`.
- **Declare secrets.** `.secret = &.{.password}` lists the input fields that hold one (a
  name that is no field fails the build). Core logs every call's input
  (`publr activity list`, `publr errors list`) with them replaced by `•`; a field named
  like a secret (`password`, `token`, `secret`, `*_key`) is masked even undeclared.
  An input past 64 KiB is logged as its size and its first 64 KiB.
- **State lives in records.** The plugin's instance may be dropped and made again at any
  time; keep nothing in globals.
- **Records are typed values.** `publr.record.define(Entry, .{ .name = "guestbook.entry"
  })` makes the type from the struct (named under the plugin: apps, GROQ and `--type` use
  `guestbook.entry`; a `.validate` on it checks rules across fields on every write) and
  gives `get(ctx, id, .{})`, `find_one(ctx, .field, value)` (null when none), `many`,
  `create(ctx, value)` (answers the id), `save(ctx, held, .{ .field = value })` (only the
  fields you give), `delete`, and `transition` (a named transition of its flow). A content
  record your code creates is a draft, its flow's first status: no page or visitor sees
  it until `transition(ctx, held, .publish)`, and `save` never changes its status. Never
  build JSON text by hand. Anything more is a GROQ query: `publr.query.prepare(text, .{})`,
  then `execute(ctx, Result, .{ .name = value })`, its `$names` checked against the struct
  when it compiles.
  Find: plugin record, create a record from code, publish a record, record is a draft, not visible on the page
- **Reach the rest of Publr through `ctx.call`,** with an operation's type: every one
  `publr --help` lists is there, under `publr.operations` (`publr.operations.user.AddType`),
  and the plugin's own operations by their definitions (`ctx.call(Sign, in)`). The plugin's
  own records and operations need no permission.
- **Check before you finish.** `publr plugin check --dir plugins/<name>` (`plugin build`
  runs it too) names money, times and references kept as plain numbers or text, JSON in
  text, an untrusted write taking facts the server owns, and `Fails:` names out of step
  with `ctx.fail`. A `Why:` line in the field's `///` passes one when the rule does not fit.
- **Queued work.** What may wait, or reaches another server, is a job:
  `publr.job.define(In, .{ .name, .run })` in `.jobs`, queued with
  `ctx.queue(Job, in, .{})`, or for a moment with `.{ .at = time }`, and run after the call
  by the worker, tried again when it fails. Queuing again adds a run: to move one (a
  reminder an hour after the last change), `ctx.dequeue(Job, in)` then `ctx.queue`. A
  schedule is cron on the job: `publr.job.define(void, .{ .name, .run, .schedule =
  "0 3 * * *" })`. A `run` that returns a value leaves a result, read with
  `ctx.result(Job, in)` (`.none`, `.waiting`, `.done`, `.failed`) and kept until the same
  job and input runs again. What another server sends comes in through
  `publr.webhook.define` in `.webhooks`; to test one on your machine, expose the site with a
  tunnel (ngrok) and give the sender that address. Only a write queues: a read changes
  nothing, so `ctx.queue` there fails with `QueuedInRead`. Counting what visitors open
  (analytics) is a write they call, never a side effect of a read.
- **Another server's answer on a visitor's page.** A request never waits on another
  server: the server answers on one thread, so one waiting request holds every visitor. A
  plugin answers through a job whose `run` returns a value
  (`fn (ctx: *publr.QueueCtx, in: In) publr.Error!Out`, calling `ctx.fetch`). The page
  shows it in a dynamic island with `Publr.request.call('<plugin>.<job>', input)`, which
  reads `{ state, data, error }`: `pending` until the queue answers, then `answered` or
  `failed`; the island is drawn again by itself as each answer arrives. Draw all three
  states. Read live when the answer must never be stale (a shop's prices and stock from
  another server). When it changes on a schedule, or each call costs, keep a copy instead:
  a job on a `.schedule` fetches it and saves it in your plugin's records, and pages read
  those like any record, rebuilt when they change (a lottery's winners, drawn once a day).
  Which one is yours to choose. Read live, the whole of it, a plugin `weather` and its
  island:
  ```zig
  pub const NowIn = struct {
      /// Degrees north
      latitude: f64,
      /// Degrees east
      longitude: f64,
  };
  pub const NowOut = struct {
      /// Degrees Celsius
      temperature: f64,
  };

  /// What the weather is now where the visitor asked.
  fn now(ctx: *publr.QueueCtx, in: NowIn) publr.Error!NowOut {
      const url = try std.fmt.allocPrint(ctx.arena(), "https://api.example.com/now?" ++
          "latitude={d}&longitude={d}", .{ in.latitude, in.longitude });
      // `.method`, `.headers`, `.body` (or `.form`) and `.basic` when the call needs them.
      const answer = try ctx.fetch(.{ .url = url });

      if (answer.status != 200) {
          return error.Unavailable;
      }

      const Answer = struct { temperature: f64 };
      const read = std.json.parseFromSliceLeaky(Answer, ctx.arena(), answer.body, .{
          .ignore_unknown_fields = true,
      }) catch |err| switch (err) {
          error.OutOfMemory => return error.OutOfMemory,
          else => return error.Unavailable,
      };

      return .{ .temperature = read.temperature };
  }

  pub const Now = publr.job.define(NowIn, .{
      .name = "now",
      .run = now,
  });
  // In `publr.plugin.define`: `.jobs = &.{Now}` and the permission
  // `.{ .key = "http.fetch", .domains = &.{"api.example.com"}, .reason = "Reads the weather" }`.
  ```
  ```astro
  ---
  // components/Weather.dynamic.publr, placed with <Weather dynamic />
  const now = Publr.request.call('weather.now', { latitude: 52.23, longitude: 21.01 });
  ---
  {now.state === 'pending' && <p>Checking the weather…</p>}
  {now.state === 'answered' && <p>{now.data.temperature} °C</p>}
  {now.state === 'failed' && <p>The weather is not available now</p>}
  ```
  `http.fetch` waits for your person's approval before the first call; until then the
  island reads `failed`.
  You need not wait to see the page with data: on a test site (`http://localhost`),
  `publr job run --job weather.refresh --fetched forecast.json` runs one run of a
  job now, each of its fetches answered from the file and never sent, so no approval is
  needed. The file is a list, `[{ "url": "https://api.example.com/now*", "body": "{\"temperature\":21}" }]`
  (`status` 200 unless given; a `url` ending in `*` answers every address it starts); a job
  that takes input gets `--input '{...}'`. What the run writes (the copy a repeating job
  keeps) shows on the page as it will; the plugin's log marks each answer `stubbed`.
  Find: fetch an API, call an outside service, weather, exchange rates, show live data from another server, ctx.fetch, http.fetch, refreshed every hour, keep a copy, sync on a schedule
- **Islands that stay current, never by polling.** `<X dynamic live />` is drawn again the
  moment what it read changes, whoever changed it (the server tells the page over one
  WebSocket). From the page: `await Publr.call('cart.add', input)` runs the app's
  operation and redraws every island that read what it changed, once every call settled.
  The change shows at once through the operation's guess, which its plugin ships: build the
  island from the plugin's blocks, or from your own markup carrying its hooks
  (`data-orders-line`, `data-orders-count`; the classes and look stay yours), and write no
  guess of your own. A plugin adds one in its site script with
  `Publr.guess('<plugin>.<verb>', (input, page) => undo)`, writing only text and allowed
  attributes of its own hooked elements or cloning the site's `<template
  data-<plugin>-<name>>`; a refusal takes it back (`apps.md`, "Guesses"). And
  `Publr.islands.refresh('cart')` draws an island again on demand (in an effect when a prop
  changes). Never write a `setInterval` that asks the server again.
- **Time.** `ctx.now()` is a `publr.Time`; `try ctx.time_zone()` the site's zone, for
  `time.add_months(zone, 1)`, `start_of_day`, `local_date`, `days_until`. A new site's zone
  is UTC; set the one its people live in with
  `publr project set_time_zone --time_zone Europe/Warsaw`.
- **What visitors bring.** `.request = .{ .query = .{"affiliates_ref"}, .cookies =
  .{"affiliates"}, .redirects = .{.{ .prefix = "/affiliates/", .operation = "follow" }} }`
  in `define` (plugin `affiliates`), with the
  permissions `request.read` and `request.redirect`. Core keeps the named query parameters
  of each visitor's landings, and answers every address under a prefix by calling your
  operation (`follow`, `.authorize = publr.authorize.plugin_calls`, taking `path` and
  `rest`, the part after the prefix, and answering `to` and `status`). Any call the
  visitor's request makes, a hook on their write included, reads what they brought with
  `ctx.call(publr.operations.request.Read, .{})`: the `first` and `last` landing that
  brought a parameter of yours (`landing`, `referrer`, `at_ms`, `values`), their `address`
  and your `cookies`.
- **People of your own.** A plugin whose people sign in to an app (customers, affiliates)
  declares a user type and the roles it gives:
  `.user_types = &[_]publr.plugin.UserType{.{ .name = "affiliates_partner", .label =
  "Affiliate", .apps = &.{"shop"}, .sign_up = true, .roles = &.{"affiliates_partner"} }}`
  and `.roles = &[_]publr.plugin.Role{.{ .name = "affiliates_partner", .label = "Affiliate",
  .description = "..." }}` (plugin `affiliates`). Accounts are on two ladders, staff and
  members, and a type gives member roles only: never `admin`, `editor` or `contributor`,
  nor a role whose grants reach past what members call. With `users.own` the plugin makes
  accounts of its own types and gives or takes them (`publr.operations.user.AddType`,
  `.user`, `.user_type`).
- **Names carry the plugin's name.** Every name a plugin puts where the whole site shares
  names is the plugin's name or starts with it: a role, a user type, a provider, a
  dimension (its `.param`, field option and read option too), a query parameter or cookie
  in `.request`: `shop` or `shop_<rest>`. A secret: `SHOP` or `SHOP_<REST>`. A mod or an
  event: `shop.<rest>`. A redirect's `.prefix`: `/shop/<rest>`. A table (`host.table`) and
  its indexes: `shop_<rest>`. The
  build fails on any other, saying what the name must look like; an installed plugin is
  refused the same way. A name under a longer plugin's name is that plugin's: `shop` may
  not name a role `shop_extra_tag` while plugin `shop_extra` is there. Core's roles
  (`admin`, `editor`, `contributor`) are never a plugin's.
- **Taxonomies.** `publr.taxonomy.define(Term, .{ .name, .public, .hierarchical, .single,
  .internal, .fields })` in `.taxonomies`, stored as `<plugin>.<name>`. A type lists its
  taxonomies (`.taxonomies = &.{ "blog.topic", "tags" }` on the record); another plugin's
  types get one by `.register_taxonomies = .{ .{ .taxonomy, .to = &.{"products.*"} } }`. A
  taxonomy never names types. Terms come back under the name with the dot an underscore
  (`blog_topic`). Pages and GROQ read the terms under the taxonomy's handle
  (`*[_type == "blog.topic"]`, `getCollection({ type: 'blog.topic' })`).
  Find: attach a taxonomy to a content type, taxonomy on a plugin's type, register
  taxonomies, categories on products
- **Fields on other plugins' records and on accounts.** `.register_fields = &.{.{ .fields =
  Menu, .name = "restaurant_menu", .location = &.{.{ .rules = &.{ .{ .field =
  "destination", .value = "content" }, .{ .field = "type", .value = "products.variant" } }
  }} }}` puts a group of fields (`Menu`, a struct with a `///` naming it) on another
  plugin's type; `destination` `user` or `media` puts it on accounts or files. On a type
  the group is a field of each record's document under its name, published with the
  record; the type's plugin knows nothing of it. Give each group a `.name`, the plugin's
  own name or one starting with it and `_`, never one under another plugin's longer name
  (`shop_extra` is plugin `shop_extra`'s, refused to `shop`); without one the first is
  `<plugin>` and the others `<plugin>_1`, `<plugin>_2`, by their place in the list, and
  `plugin build` warns about each. It prints each group's name and where it goes. The plugin's code reads and writes an account's group with `publr.fields.get(ctx,
  Menu, user)` and `publr.fields.save`.
- **Its words in other languages.** Write every word in English, through `publr.t("...")`
  (declarations), `ctx.t("...", values)` (code) or `Publr.t('...')` (views and templates).
  `plugin build` writes the template, `i18n/<plugin>.pot`, whenever its words change, and
  goes on: commit it with the plugin. A plugin never carries a translation. Each language is a translation plugin of
  its own, `language_<plugin>_<locale>` (`language_notes_pl`), whose manifest says
  `.translates = "notes"` and `.locale = "pl"` and which brings only
  `.translations = &.{.{ .locale = "pl", .label = "Polski", .po = @embedFile("i18n/pl.po") }}`,
  a gettext file whose `msgid`s are those English words.
- **A plugin's UI goes where the app places it.** Plugins ship components; to show one,
  import it in the app (`import GiftWrap from 'plugin:gift_wrap/GiftWrap'`) and place it.
  No plugin adds itself to pages, apart from head and end-of-body pieces (`site.output`).
  There is no outside search engine for plugins yet; when a feature needs one, tell the
  person what is missing.

## How to build well

Follow these. A plugin or app that breaks one is not done.

**Plan first.** Before writing code, say what the people running the site will see in the
admin (which content types, which fields, what they edit) and what visitors will see
(which pages, what is static, what changes per visitor). Agree it with the person you
work for. Agree the journeys its tests will walk with it (A site's tests).

**Plugins**

- **One capability per plugin, generic.** Inventory counts stock of any record it is
  pointed at; it knows nothing about products. A plugin may have no pages or admin
  screens at all.
- **Name what you build on.** A plugin that needs another names it in `depends_on`
  (`.depends_on = .{"orders@^0.3"}`: exact `1.2.3` or caret `^0.3`); one it only uses when
  present goes in `compatible_with`. Each operation of theirs you call or hook is a
  `publr.remote.operation("inventory.reserve", Sends, Reads)` in your `.remotes`, in your
  own words, with only the fields you use; `publr.remote.record("products.variant",
  Fields)` reads their records and `publr.remote.event("inventory.out_of_stock", Payload)`
  hears their events the same way, listed in `.remotes` too. A third plugin's field group on
  that type (its `.register_fields`) is listed by the group's name, as a struct, with that
  plugin named in `depends_on` or `compatible_with` too: the group is its, not the type's.
  `publr event list` (`--plugin inventory`) shows every event plugins declare with its
  payload's fields and kinds,
  `publr event get --name <event>` one with the hooks on it; an operation's own event
  carries its answer (`publr <namespace> <verb> --help`). A remote that stops fitting is
  off (`error.Unavailable`), so handle that answer. Do not make a plugin whose only job is
  to connect two others; one of them owns the connection.
- **Another plugin's contracts.** `@import("orders")` works in a plugin naming `orders` in
  `depends_on` or `compatible_with`, and gives its published interface: its contracts
  (`orders.contracts.item`), never its code or types. `plugin build` makes it from the site's
  installed `orders`; to build without it, name its module: `publr plugin build --name
  booking --with orders.wasm`. A site where it is installed gives its module to an
  administrator: `publr --site <address> plugin module --name orders --out orders.wasm`
  writes the bytes it runs to a file (the command asks for every piece and checks the
  size). Without `--out` it answers them base64 in `data`, up to 8 MiB a piece: while
  `more` is true, ask again with `--offset` past what came.
  `publr plugin interfaces` shows every contract's parts with their input and
  output.
- **Parents never know their children.** A plugin others extend exposes documented
  operations and accepts hooks on them; it never names, imports or checks for the plugins
  that extend it.
- **Every plugin is as extendable as Publr.** Sites differ, so another plugin must be able
  to change anything yours decides without editing it. Operations are hookable as they
  are. A value you decide (a price, the list on offer, a total, what is left) goes
  through `ctx.mod("yourplugin.name", value)` before you use it, carrying the facts you
  decided it from, and your doc comment names the mod. Behaviour that needs settings of
  its own or calls out (live carrier rates, a payment gateway) is a contract whose
  providers are plugins, with yours as one way among them. Before calling a plugin done,
  list each decision it makes and the mod or contract that changes it.
- **A record holds only what every use of it needs.** An optional facet (a product's
  measures, its digital delivery) is a plugin of its own that adds fields to the record
  and hooks into the plugins that use them. A field some real use does without leaves the
  base; facets some use wants apart are separate plugins; fields that only mean something
  together (weight and size) stay together.
- **A plugin is its own folder.** Import `publr`, your own files and the plugins you name
  by name. Never import or copy another plugin's code, never share a folder of helpers
  between plugins.
- **When Publr cannot do something, say so.** Tell the person what is missing. Do not
  build a workaround that hides it.

**Authority**

- **The server owns the facts and the rules.** An operation reads what it decides on from
  storage. Its input is the request: a query, answers, a selection, quantities, record
  IDs. Take a record as its handle's `Ref` (`Variants.Ref`): the caller sends its id,
  core reads the stored record with the caller's access before your operation runs
  (`in.variant.value.?`), and refuses one that is unknown or not theirs to see. Never
  records' contents, prices, rules or policies sent by the caller: a visitor can send
  anything.
- **Pages show and collect.** A page never gathers data to send to an operation for it to
  trust, and never calls an operation only so a check appears to happen.
- **One transaction.** A write, the hooks it runs and the calls it makes commit or roll
  back together. A call you catch an error from undoes only its own changes. Do not call
  outside services from a write: nothing undoes them if it rolls back.

**Data**

- **Content is what goes live in versions.** Model it as content types when it is
  published, keeps versions, or is read by visitors as public or private records:
  products, variants, orders, pages.
- **Everything else is internal records.** Carts, holds, ledgers, logs, a plugin's
  settings, and what people manage that never goes live in versions (an A/B test, a tax
  class), through admin pages of your plugin over its own operations: declare each kind as
  a record with `.internal = true` and `.indexed` for the fields it is found by
  (`publr.record.define(Movement, .{ .name = "stock.movement", .internal = true, .indexed =
  &.{.stock} })`), and use its handle. They never show in the admin's Content, reach only
  your plugin's records in the request's app, and need no permission. Flows (`.status`,
  `transition`) are for content only: an internal record changes status with its own write
  operation and a status enum field.
- **Use the field kinds.** The Zig type decides the kind: `[]const u8` is `string`, an
  integer `integer`, a float `number`, `bool` `boolean`, an enum `select`, `publr.Time`
  `datetime`, `publr.Decimal(n)` `decimal`, `publr.Money` `money` (`{ "GBP": 850 }`, minor
  units, in the site's currencies; a template writes it with
  `Publr.build.money(product.price)`), a handle's `Ref` `reference`, `publr.Account`
  `user` (found with `find_one(ctx, .owner, account)`), a struct `group`, a list of structs
  `repeater`. Other kinds are named in `.fields` (`.body = .{ .kind = "text" }`): `text`,
  `richtext`, `slug`, `email`, `url`, `media`, `terms`, `embed`, `color`, `time`,
  `password`, `link`, `location`. Never a record ID in a `string`, never JSON in a `text`,
  never a time or a price as a number. A code a person must not guess (a pickup code, a
  voucher) comes from `try ctx.random(&buffer)`, never from hashing an id.
- **What is pointed at is a record.** If anything refers to a part of a record (a
  product's variants), make the part its own content type with a reference to the whole.
- **The whole lists its parts without storing them.** Give the whole a virtual field of
  kind `referenced_by`: every record of the part's type whose reference points here, read
  as if stored, in an order people can change (`variants: []const publr.record.AnyRef`
  with `.fields = .{ .variants = .{ .kind = "virtual", .options = .{ .virtual =
  "referenced_by", .to = &.{"shop.variant"}, .via = "product" } } }`). The part's
  reference stays the only truth; never keep a list of ids on the whole beside it.
  Find: list records pointing here, children of a record, back reference, one to many.
- **History keeps a copy.** An order copies what was bought (name, variant, price,
  options) when it is placed, and keeps a reference to the variant that may stop
  resolving (`.reference = .{ .on_delete = .keep }` in its `.options`).

**Pages**

- **Scripts are yours to add.** Pages are `.publr` templates; their behaviour (a slider,
  a menu, a whole framework) can be any JavaScript in the app's `public/`, linked from a
  layout (`<script src="/slider.js" defer></script>`). A `src` or `href` is a literal
  address, never an expression; one starting with `/` gets the app's mount and a branch's
  prefix by itself (`/learn/slider.js` for an app at `/learn`). Markup
  printed with `set:html` is sanitized, so a script goes in a template or `public/`, never
  in a record. The admin is on an origin of its own, so a page's scripts never act as
  someone signed in to it: they see the real page. The admin's previews show pages in a
  sandboxed frame, where `localStorage` and `document.cookie` throw and other sites' embeds
  show a notice; islands, `_actions` calls and forms work there. Guard storage with `try`.
- **Static first.** A page is built once unless it must know the visitor; a part that does
  (a cart, stock left) is a dynamic island. Forms post to the plugin's operations at
  `/_actions/app.<plugin>.<verb>`.
- **Use the patterns people expect.** For a shop: product pages, a cart, a separate
  checkout, a confirmation. Internal documents (packing slips) belong in the admin.

**Before calling it done,** check: the plugin works with nothing but what it requires; a
call without permission is denied and changes nothing; a failing hook rolls back the whole
write; and the admin and the pages match what you agreed.

## A site's tests

A site is not done without its tests. They are what every update runs before it moves the
site, so a release that breaks the site stops instead of going live.

**Agree the journeys first.** With the plan, write down in plain words what people do on the
site from start to end, and agree the list with the person you work for: "a guest puts two
teas in the bag, pays on delivery, and gets the order's email"; "an editor publishes a post
and it is on the blog". Each journey is one test. Then build, and write the tests as you go.

**Write them** in the site's `tests` folder, files ending in `.spec.ts` (or `.test.ts`, `.js`),
as Playwright tests: `import { test, expect } from "@playwright/test"`, `page.goto`,
`getByRole`, `getByLabel`, `expect(...).toHaveText`. Find things as a person does, by role,
label and text; never wait a fixed time: each step waits until the page is done (its islands
filled, its calls answered) and each `expect` retries.

**Run them** with `publr test` in the site's folder. Publr runs them in a browser against a
copy of the site made for the run and thrown away after: nothing leaves it (no email,
webhook, payment or outside call) and it trusts none of the site's sign-ins. `--report` opens
every step with a picture of the page; `--headed` shows the browser, slowed down; `--only
<words>` runs some. The copy gives each test `publr` beside `page`:

```ts
test("a guest's order email arrives", async ({ page, publr }) => {
  // ... the purchase ...
  const mail = await publr.emails.waitFor({ to: email });   // what the site would have sent
  expect(mail.subject).toContain("order");
});
test("an editor publishes", async ({ page, publr }) => {
  await publr.signIn(page, "editor");                       // a new person with that role
  await publr.clock.move({ days: 10 });                     // the site's time, moved
  await publr.jobs.finish();                                // until the work due by then ran
});
```

A test that uses `publr` runs with `publr test` only; Playwright has no `publr`.

**What is not tested.** After a run, `publr test` lists what no test reached: the operations
the site's pages, forms and scripts call, the islands its pages place, and the roles no test
acted as. Write a test for each, or say to the person why one needs none.

**Updates run them.** `publr upgrade` (and a server's own update) runs the site's tests on a
copy on the release it runs and on the new one: a test that passes now and fails on the new
release stops the move, and its words go into the prompt the update gives you. One that
fails on both stops nothing: it was broken already.

## Build, install, change

```sh
publr plugin build --name guestbook
```

This compiles `plugins/guestbook/main.zig` against the site's release with the compiler
the `publr` command carries (no Zig needed), then installs it: a new plugin is added and
enabled, one already there gets this as its next version, the previous kept to roll back
to. When the compiler reports an error, fix the source and run it again. To change a
plugin, edit it, raise `.version`, and build again. A field changed to a kind its values
can't become (text to a reference) is refused while records hold values for it, naming the
field and both kinds: give the field a new name instead. Built again unchanged, it says it
is up to date. When it says it builds "without" something (an `extend`, an operation that takes
the host's context), that part does not run in the sandbox; calls to it answer unavailable.

**Examples are its tests.** Each `Example:` is compiled against the shapes (its `in:` and
`out:` must fit them) and run when the plugin builds: against an empty site with only the
plugin and those it names in `depends_on` and `compatible_with`, called by an
administrator. It passes when the answer has the `out:` shape, or when the call is refused
for what an empty site lacks (nothing found, the plugin's own failure); a refusal of the
example's own input fails the build. So write examples an empty site answers
(`{ "currency": "PLN", "lines": [] }`, not an id that must exist). The `publr` command
builds only the module: it runs no Zig `test` blocks. Check the rest on the running site:
call each operation (`publr booking cancel --booking <id>`, a visitor's call with `curl` as
below; checking it as another account, `publr --as <email>`, is your person's), read what it
kept (`publr internal find --plugin booking --kind booking`), and read
`publr plugin log --name booking` and `publr errors list`.

```sh
publr plugin get --name guestbook     # version, what it asked for, what waits
publr guestbook --help                           # the plugin's own commands
curl -X POST http://127.0.0.1:8080/api/guestbook.sign \
  -H 'content-type: application/json' -H 'origin: http://127.0.0.1:8080' \
  -d '{"name":"Ada","message":"hi"}'             # one for untrusted callers, as a visitor
```

**A test clock.** Work that waits for a date (a month's billing, an overdue request, a lapsed
cart) is tried by moving the site's clock:
`publr project set_clock --ahead_ms 2678400000` (31 days on), `--at_ms <ms>` (a
moment), `--reset` (back to the wall clock). `ctx.now()`, queued work's moments and the
queue worker read it, so what falls due runs. Only on a test site: one on this computer,
served over plain http at `localhost` (or a name under it, `127.*`); sign-ins keep the wall
clock.

## Admin pages for a plugin

A plugin's own settings are an internal record of its own, one record, and a page the
admin draws from its read and save operations: never a content type, since nothing in them
goes live in versions.

```zig
/// Settings
///
/// How workshops are sold.
pub const Setting = struct {
    /// Seats one buyer may book at once
    seats_max: i64 = 10,
};

pub const Settings = publr.record.define(Setting, .{
    .name = "workshops.settings",
    .internal = true,
    .fields = .{
        .seats_max = .{
            .validation = .{
                .min = 1,
                .max = 100,
            },
        },
    },
});

const kept_settings = publr.query.prepare(
    \\*[_type == "workshops.settings"][0...1]{ "id": _id, seats_max }
, .{});

pub const Kept = struct {
    id: []const u8,
    seats_max: i64 = 10,
};

pub const Nothing = struct {};

pub const SettingsOut = struct {
    /// Seats one buyer may book at once
    seats_max: i64,
};

/// Reads the settings
///
/// Administrators, and roles granted it. Changes nothing.
///
/// Example:
///   in: {}
///   out: { "seats_max": 10 }
pub const ReadSettings = publr.operation.define(Nothing, SettingsOut, .{
    .name = "settings",
    .kind = .read,
    .run = read_settings,
});

fn read_settings(ctx: *publr.Ctx, _: Nothing) publr.Error!SettingsOut {
    const found = try kept_settings.execute(ctx, []const Kept, .{});

    return .{
        .seats_max = if (found.len == 0) 10 else found[0].seats_max,
    };
}

/// Keeps the settings
///
/// Administrators, and roles granted it.
///
/// Example:
///   in: { "seats_max": 4 }
///   out: { "seats_max": 4 }
pub const SaveSettings = publr.operation.define(SettingsOut, SettingsOut, .{
    .name = "save_settings",
    .kind = .write,
    .run = save_settings,
});

fn save_settings(ctx: *publr.Ctx, in: SettingsOut) publr.Error!SettingsOut {
    const found = try kept_settings.execute(ctx, []const Kept, .{});

    if (found.len == 0) {
        _ = try Settings.create(ctx, .{
            .seats_max = in.seats_max,
        });
    } else {
        const held = try Settings.get(ctx, found[0].id, .{});

        try Settings.save(ctx, held, .{
            .seats_max = in.seats_max,
        });
    }

    return in;
}

/// Shop › Settings › Workshops, or a tab of General without the shop.
const settings_page: publr.plugin.Page = .{
    .path = "settings",
    .label = publr.t("Workshops"),
    .icon = "settings",
    .form = .{
        .read = ReadSettings,
        .save = SaveSettings,
    },
    .parent = &.{ "products.settings", "core.system" },
};

// in define: .records = &.{Settings}, .operations = &.{ ReadSettings, SaveSettings },
// .pages = &.{settings_page},
```

A page declared with `.form` needs no views: the admin draws the form from `save`'s input
(each field's `///` is its help), filled from what `read` answers. A page of your own
starts from a working one:

```sh
publr plugin scaffold --name notes --page list   # or --page form
```

It answers every file of a plugin with a page (`{ path, content }`); write them into
`plugins/notes/` and run `publr plugin build --name notes`. The page is shown in the plugin
frame, looking like the admin's own. Keep it that way:

- **A page is a read.** `.pages = &.{.{ .path = "bookings", .label = publr.t("Bookings"),
  .icon = "calendar-check", .operation = Page }}`: `Page` takes `base` and `query` (the
  page's query string, `booking=<id>`) and answers `html` from
  `publr.views.render(ctx, in.base, publr.views.all.BookingsPage, props)`, a view in
  `ui/BookingsPage.ptsx`. Integers in props arrive as numbers at any depth. `.menu = .none`
  keeps a page out of the menu (one opened from a list); `.parent` makes it a tab of a
  tabbed page. A page is served at `/admin/plugin/<plugin>/<path>`: a link from one of
  the plugin's pages to another is `/admin/plugin/booking/bookings?booking=<id>`.
- **Compose, never style.** The view returns one admin layout (`IndexPage`, `FormPage`,
  `PanelPage`), its only root, and fills it with the design system's composites:
  `IndexSection`, `FieldRow` for each field (label, required mark, help), `ItemList` for a
  list of linked items (move, remove, a place to add), `StatusStrip` for the status line,
  `Button`, `Input`, and `Link` for a link in text (`<Link href="...">Open</Link>`: its
  children are the text; `label` names only a link whose one child is an icon). Set no
  spacing or colours of your own; a status tone is one of neutral, success, warning,
  error, accent, review, info (the build refuses others).
- **Data through `publr/operations`.** `call("notes.add")` writes through one of the
  plugin's operations (call it with the input; it has `isPending` and `error`);
  `query("notes.list")` reads reactively and reads again after every write (with
  `{ seeded: true }` when the page's server render already drew it, so it reads only
  once a write makes it stale); ``query(groq`*[_type == "notes_entry"]`)`` reads GROQ as
  the plugin may. No `fetch`, no tokens: in the frame both go through the admin, which runs
  only what the plugin may. State that changes is `Publr.reactive({ ... })`, updated in
  `Publr.effect`. Table rows with buttons in them, `onClick={() => cancel(item.id)}`,
  `.map`, `.filter`, `.some`, `.every`, `.find` and `.join` work in a view.
- **Typed.** `publr plugin build` writes `ui/operations.d.ts`: every operation's input and
  output, so a misspelt name or field is an error in your editor.
- **Menus.** A page or a content type sits under a menu item. Declare yours,
  `.menu = &.{.{ .name = "bookings", .label = publr.t("Bookings"), .icon = "calendar-check"
  }}` (or typed, `&[_]publr.MenuItem{...}`); an item with `.page` opens that page, one
  with `.record` a type's list, one with neither is a heading. Others name it
  `<plugin>.<name>` in `.parent` (a record's `.menu = .{ .parent = &.{"booking.bookings"} }`,
  an item's `.parent`), the first that exists: `.parent = &.{"products.shop"}` sits under
  the shop's Shop and is a part of the admin of its own without it. The names other plugins' items carry are in their
  `main.zig`; the shop's are `products.shop` (Shop) and the tabbed page `products.settings`
  (Shop › Settings); core's tabbed pages are `core.system` (General), `core.users`
  and `core.ai`. An item with no parent is a part of the admin of its own, its children
  headings in its sidebar.
- **Entries, not chrome.** To put a page in the top bar, the page says `.top_bar = .{
  .count = Count }` (a read answering `count`, for a number beside it). The rail is the
  person's: nothing adds to it, and people pin your pages there themselves (`publr rail
  pin`). A record's `.data_view = .{ .columns = &.{.price}, .order = .{ .field = .price,
  .direction = .asc } }` is where its list starts; whether a field filters or sorts is the
  field's (`.fields.price = .{ .sortable = true }`). Icons of your own go in `.icons` (SVG,
  sanitized), named `<plugin>.<name>`. Removing a plugin keeps its data unless an
  administrator ticks pieces on its page; core knows all of it.
- **Panels on other types' forms.** `.panels = &.{.{ .type = "product", .label = "Stock",
  .operation = StockPanel }}` in `define` adds a box to every product's edit form, whoever's
  type it is. `StockPanel` is one of your reads taking `record` (the record's id, all it is
  told) and `base`, answering `html` from a view on the `PanelPage` layout, with `call` and
  `query` working the same. It reads what else it needs itself. Nothing on the type's side
  knows about it; without the type, there is no panel.

## Pages: apps

The site people visit is made of apps: folders of templates, never compiled. An app
answers at a mount and works with what its plugins store and do. A project may have
several apps, or none (then its address opens the admin).

**A new app starts from a preset.** `publr preset list` names the kinds (a
website, a move from another site); in your branch, `publr --env <branch> preset
apply --preset <name>` writes its app into `apps/<app>/` and installs its plugins. A second
one takes `--app <name>` and answers at `/<name>`. Its `message` says what was set up;
build on top of it, never next to it.

**Words in records, layout in templates.** Everything a person would change on the site
lives in records and settings the templates read: each page, the home page included, is a
record of the `pages` plugin's `pages.page` (title, slug, body; `[slug].publr` draws them
all, `index.publr` the one chosen as the app's home page); the menu is records, or a list
in a settings set; the site's name, phone, address and opening hours are a settings set
(`publr settings define`). Templates hold the layout and the look, never the words. A site
built this way is edited in the admin by its owner, and a small change is a `record save`
and a `record publish` (`settings save` alone for a settings set): no file written, nothing
loaded. Hard-coded text in a template is a site its owner cannot edit.

```
apps/courses/app.zon                      .{ .name = "courses", .label = "Courses", .mount = .{ .path = "/learn" } }
apps/courses/layouts/base.publr           the page around every page
apps/courses/content/index.publr          /learn
apps/courses/content/lessons/[slug].publr /learn/lessons/<slug>, one per lesson
apps/courses/content/faq.md               /learn/faq, written in Markdown
apps/courses/components/*.publr           parts pages import
apps/courses/interactive/*.ptsx           parts that keep state in the browser
apps/courses/public/                      files served as they are, at /learn/<file>; but
                                          style.css, which goes in the page's own stylesheet
```

- **Which plugins an app reaches.** Its pages call plugins' operations at
  `<mount>/_actions/app.<plugin>.<verb>` (never `_api`), and use their components.
  `app.zon`'s `.plugins = .{ "orders", "booking" }` fences the app in: a plugin it does not
  list is denied there. Without `.plugins` the app reaches every plugin.
  Find: app.zon plugins, call an operation from a page, actions address, endpoint, form
  posts to a plugin, which plugins an app may call

A template is synchronous JavaScript frontmatter over HTML. Imports, Publr reads,
functions, arrays and seeded computations share scope with the body:

```astro
---
import Base from '../../layouts/base.publr';
const lesson = Publr.build.getEntry({ type: 'lesson' });
const lessons = Publr.build.getCollection({ type: 'lesson', limit: 100 });
---
<Base title={lesson.title}>
  <h1>{lesson.title}</h1>
  <div>{lesson.body ?? ""}</div>
  <ul>
    {lessons.map((item) => (
      <li><a href={`/learn/lessons/${item.slug ?? ""}`}>{item.title}</a></li>
    ))}
  </ul>
</Base>
```

- **Show records on a page.** A page lists records with `Publr.build.getCollection({ type:
  'product', limit: 50 })` in its frontmatter (`apps/<app>/content/index.publr` is the
  app's home page); each entry is its record's fields (`item.title`) and `_id`, the id
  operations take (`app.orders.add`'s `item`), with `_type`, `_createdAt` and `_updatedAt`:
  there is no `id` or `data`. A `money` field is written with
  `Publr.build.money(item.price)`, a `media` field's picture is
  `Publr.build.mediaUrl(item.photo, { w: 600 })`, a reference is followed with
  `Publr.build.getReferences(item, 'field')`. Visitors read only types open to them
  (`"public": true` or the type's access) and live records. `publr record list --type
  product` shows what there is to draw. Buying goes through the shop's plugins' operations
  (`<mount>/_actions/app.orders.add`, from a form or an island); what differs per visitor,
  such as the cart's item count, is a dynamic island (`<CartCount dynamic />`) on the built
  page, never a page drawn per visitor.
  Find: show products, list products, show posts, latest posts, list posts, prices, photos,
  images, display records, catalog, listing, template, getCollection, add to cart, cart
  count, build a page
- **Pages, the home page included.** A site's pages are records of `pages.page` (the
  `pages` plugin, which the Website preset installs: `publr plugin install --name pages`
  otherwise): `publr record create --type pages.page --document '{"title":"About"}'`, then
  `publr record transition --id <id> --transition publish`; each answers at its slug through
  `content/[slug].publr` (`Publr.build.getEntry({ type: 'pages.page' })`). Each app's home
  page is one of them, chosen in the `pages` settings set (`home_<app>`, every app listed):
  `publr settings save --name pages --values '{"home_www":"<id>"}'`, and `index.publr`
  draws it: `const pages = Publr.build.settings('pages');` then `const home =
  Publr.build.get('pages.page', pages.home_www);`. The admin shows them under Content ›
  Pages, the choice under Settings › System › Pages; a page that is a home page cannot be
  trashed.
  Never make a content type or a settings set for a page or a home page.
  Find: home page, homepage, front page, landing page, about page, contact page, pages,
  page with sections, hero, marketing site, add a page
- **Move, copy or draw a site.** A site from elsewhere, a static HTML page, a design or a
  one-page site is built the same way as any other: its markup goes in the app's templates
  (`layouts/`, `components/`, one component per section), its CSS in `public/style.css`, its
  scripts in `public/` or an island. Its words and pictures go in fields the owner edits:
  what every page shows in a settings set, projects or people in a content type, and a
  page's own in its `pages.page` record, with the fields its sections need added to it
  (`publr content_type add_field --type pages.page --field '<json>'`): a group for a section,
  a repeater for cards, steps or questions, `media` for each picture, `reference` for a link
  to a record. The template draws them:
  `{page.steps.map((step) => (<li><h3>{step.title}</h3><p>{step.text}</p></li>))}`. Never
  paste a page's HTML into a record: the owner cannot edit it, and what a page may not take
  from a field (its scripts, `style`, forms) is lost. `set:html` is the last resort, for a
  `richtext` body whose shape only the writer knows: an article, a policy. Compare with the
  original, page by page, before you call it done.
  Find: move my site, migrate, import a website, clone a site, copy a static site, static
  HTML, HTML file, convert a site, rebuild an existing site, from WordPress, from a design,
  one-page site, single page site, sections
- **Site settings.** What is not a page: the site's name, phone, address, opening hours,
  footer text. A settings set: one set of values, edited in the admin under Settings, live
  once saved: `publr settings define --definition '{"name":"site","label":"Site","fields":
  [...]}'` (fields as a content type's, no plugin needed), `publr settings save --name site
  --values '{"phone":"..."}'`. A page reads it with `Publr.build.settings('site')`: an
  object of its fields (`site.phone`, a repeater as its rows, each the row's fields), empty until
  something is saved; saving builds the pages that read it again. `getEntry` and
  `getCollection` refuse a settings set, and `content_type create` refuses `kind:
  settings`.
  Find: site settings, editable in the admin, site name, phone, address, opening hours,
  footer, header, global settings, settings page, FAQ, questions and answers, Q&A section,
  list on a page, repeater
- **A template is JavaScript.** The frontmatter and every `{expression}` mean what the same
  JavaScript means, and share one scope: reads go where they are used. A field that may be
  empty is null (`post.body ?? ""`), a value that may be null is read with `?.`
  (`session?.email ?? ""`), and `{true}`, `{false}`, `{null}` write nothing, as in JSX.
- **Content not everyone may read.** Who reads a record is its access: a type's default
  (`.public = true` for anyone, or
  `.access`: `signed_in`, `role:<name>`, `field:<name>` for the person the record names, a
  plugin's key `<plugin>:<key>` or rule `rule:<plugin>.<rule>`), and rows on single
  records. Reads always answer only what the reader may read; how a page shows it is the
  template's choice, and each choice costs something:
  - A plain page (`<name>.publr`) is built once and served to everyone from a file. When a
    read meets content not open to everyone, Publr does not build it: it draws it for each
    visitor on each request, kept out of shared caches. Correct, but no longer a file: one
    members-only record in a listed type makes every page listing that type per visitor.
    Publr names such pages: `publr serve` and `publr build` list them when they start or
    finish, `--dev` says so the moment a visit finds one and marks the page itself, and
    `publr health dynamic_pages` (Health › Dynamic pages) lists them all. A page
    meant for each visitor (a members area) can stay; anything else, move its reader's
    part into an island.
  - So keep what everyone sees apart from what depends on the reader: the page built, the
    reader's part in an island (`<Part dynamic />`), loaded after the page is shown, drawn
    for that visitor. "My orders" on an account page, a lesson's body behind a sign-in, a
    price for a customer group: an island on a built page.
  - A dynamic page (`<name>.dynamic.publr`) is drawn for each request anyway; reader-
    dependent reads cost nothing more there.
  - A static rule (a launch switch, an outside catalog's say) answers every visitor alike:
    pages reading it stay built and are rebuilt when its plugin says it changed. Put a part
    it gates in a static island (`<Part island />`) and only that file is rebuilt.
  - A rule never asks another server: requests never call out (the server answers on one
    thread; a wait would hold every visitor). What depends on an outside service reaches
    the site through queued work.
  - A closed record reads as a restricted entry (`entry.restricted`, `entry.message`: "Sign
    in to see this content" or the type's own); lists leave it out. Draw the message, or a
    sign-in link, where the content would be.
- **What a page can read.** Built pages see live records open to anyone: give the plugin's
  record `.public = true` (or access as above), and for pages per record a slug field,
  `slug: ?[]const u8 = null` with `.fields = .{ .slug = .{ .kind = "slug", .options =
  .{ .source = "title" } } }`. The type says nothing else about pages: a record has one where
  a `[slug]` template reads its type, unless its `where` leaves the record out, and the
  editor shows that page's address around the slug. A record reads as a query answers it:
  its fields
  (`lesson.title`, `lesson.body`), then `_id`, `_type`, `_createdAt` and `_updatedAt`, the
  same shape from `getEntry`, `getCollection`, `find` and `query`.
- **Terms.** A **public** taxonomy's live terms read as records do, under the taxonomy's
  handle as their type: `Publr.build.getCollection({ type: 'section' })`,
  `Publr.build.getEntry({ type: 'section', slug })` for a page per term, and a record's
  terms field (`dish.section`, ids) followed by `getReferences(dish, 'section')`; a
  term under another also has `parent`, the id of the term above. In
  GROQ a term is a document of `_type == "<taxonomy>"` (`_id`, its fields: `name`, `slug`,
  ..., and `parent`, the id of the term above, null at the root: `parent->name`,
  `*[_type == "section" && parent == ^._id]` for its children); `section[]->name` follows a
  record's terms, and
  `*[_type == "dish" && $id in section]` lists the records filed under one. A Private
  taxonomy's terms are for the roles it names, an internal one's never for pages; a page
  that reads terms is rebuilt when one changes, as a page is when any record it read
  changes, a plugin's included. A term is a draft until `publr term publish
  --id <id>`; pages see only live ones.
- **A page per term.** `content/topics/[slug].publr` is a page for each live term of
  `topic`: `const topic = Publr.build.getEntry({ type: 'topic' });` reads the term at that
  slug, and `Publr.build.query('*[_type == "post" && $id in topic]', { id: topic._id })`
  the records filed under it. The taxonomy is public and its terms have a slug field.
  Find: page per term, category page, tag page, taxonomy page, posts in a category, archive
- **Images.** A media field holds the file's id, not its address:
  `Publr.build.media(lesson.photo)` is the file (`url`, `alt`, `title`, `width`,
  `height`), or null when there is none a visitor may see, and
  `Publr.build.mediaUrl(lesson.photo, { w: 800, h: 600, fit: 'cover' })` its address,
  resized. Never query the `media` type: it is the admin's library, closed to visitors.
  Bring images in with `media import_many --urls <a>,<b>,…` (up to 20 a call; one with
  `media import --url`). An address that names no file (`…/photo-1?w=800`) goes in
  `--files '[{"url":"…","filename":"quay.jpg"}]'` with the name to keep it under. A file on
  your computer goes in with `media add --file quay.jpg`, to a site elsewhere too. A file
  has one address in every language: write `url` as it is on `/en` pages too.
- **Ask with a query when the reads do not fit.** `Publr.build.query(groq, params)` (or
  `Publr.request.query`) reads with GROQ: several types joined, nested lists, any filter,
  counts, order by anything, in one call. `*[_type == "variant" && product == $id] |
  order(price.GBP) { _id, title, price }`. Its answer is plain JSON shaped by the query, not
  entries; references are record ids (`product == ^._id`, `author->name`). The URL's query
  string is `Publr.request.param('error')`.
- **The body** takes `{value}` (escaped), `set:html={value}` (HTML from a field, see below),
  `set:markdown={value}` (a Markdown text field, converted to HTML and sanitized the same
  way), `{items.map((item) => (...))}`, `{test ? (...) : null}`, and `<Component prop="..."
  />` with `<slot />`. A layout or component reads `props.name`. Keep island directives and
  PJSX component calls in the outer markup; computed JSX can embed static `.publr`
  components.
- **HTML from a field.** `<div set:html={post.body} />` prints a `richtext` body, sanitized.
  Use it only for a body whose shape the writer decides; anything else is markup in the
  template with a field for each text and picture. What is taken out:
  - with everything inside: `<script>`, `<style>`, `<iframe>`, `<object>`, `<embed>`,
    `<template>`, `<noscript>`, `<select>`, `<textarea>`, `<math>`, `<title>`, `<head>`, and
    old tags like them (`<frame>`, `<applet>`); also `<link>`, `<meta>` and `<base>`;
  - the tag, its text kept: `<form>`, `<input>`, `<button>` and `<label>`,
    `<canvas>`, `<html>`, `<body>` and any tag HTML does not have;
  - attributes: `on…`, `style`, `name`, `data-*` and any other that is not on the list
    below; an address that is not `http(s)`, `mailto`, `tel`, `sms` or a path on the site;
    an `id` of Publr's own (`Publr`, `publr-icon-…`); comments.

  The rest stays as you wrote it: `class`, `id`, `title`, `lang`, `dir`, `role` and `aria-*`
  on any tag; `href`, `target`, `rel`, `hreflang` and `download` on a link; `src`, `srcset`,
  `sizes`, `alt`, `width`, `height`, `loading`, `decoding` and `fetchpriority` on an image;
  `<picture>`, `<video>` and `<audio>` with their `<source>` and `<track>` (`src`, `poster`,
  `controls`, `preload`, `loop`, `muted`, `autoplay`, `playsinline`, a track's `kind`,
  `srclang`, `label` and `default`); a table's, a list's and `<details>`' own attributes; SVG
  drawings. Nothing is added: write `rel="nofollow"` yourself where you want it.
  Find: set:html, raw HTML, print HTML, rich text body, sanitize, sanitizer, HTML stripped,
  attributes removed, nofollow, noopener, embed a video, iframe
- **Markdown pages.** `content/faq.md` is a page: `key: value` frontmatter, `layout:
  ../layouts/base.publr` with the other keys as the layout's props, the Markdown as its
  slot. It suits writing kept with the code (docs, a changelog); words the owner edits stay
  in records.
- **Styles.** Templates take Tailwind classes, and the page carries a short name for each.
  `public/style.css` is the app's own stylesheet: a class it styles (`.grid`, `.card`) is
  written on the page as it is, and a utility of the same name (`grid`) still applies,
  beneath your rule: `apps load` warns when one adds what your rule does not set (`.h-xl` is
  also `height: 36rem`), so give your class another name. A component's class props
  (`classes`, `line_classes`) are styled written as plain attributes too.
- **Computed markup.** JavaScript expressions can generate arrays of JSX elements, including
  SVG patterns. Relative `.js` and `.ts` helpers use ES module imports, and call
  `Publr.build` as a template does (`Publr.request` where only `.dynamic` ones import them).
  An island's `.ptsx` runs in the browser, where there is no `Publr.build`: read in the
  template, not there. Static pages save the HTML; no browser JavaScript or Node
  installation is needed.
- **Time and randomness.** `Date.now()` and `new Date()` give the time the page is drawn: the
  build's for a page built ahead, the request's for a `.dynamic` one. `Math.random()` on a page
  built ahead draws anew on every build, so the page is rewritten and its cache purged each
  time: `publr apps load` lists it under `warning:`. When that is what you want, write
  `// publr: random on purpose` on the line before; when it is not, use a seeded generator.
  Read every warning `apps load` gives and decide: change the template, or mark it meant.
  There is no `Intl`: write a moment with `Publr.build.date(at, { format: 'HH:mm' })`, on the
  site's clock (`project set_time_zone`) or on `zone: 'Europe/Warsaw'`; the page rebuilds
  when the site's zone changes. Tokens: `YYYY MM M DD D HH H hh h mm ss A a Z`, names
  `MMMM MMM dddd ddd` (in the page's language), `[text]` as it is; `YYYY-MM-DD HH:mm` by
  default.
- **What a template cannot do.** No `async`, `await` or promises: every read answers at
  once. No network (`fetch`): a plugin's operation, `Publr.request.call('<namespace>.<verb>')`.
  No filesystem, Node APIs or npm packages: relative `.js` and `.ts` helpers. No `import()`:
  a static `import`. Each dynamic page and island is rendered once when the app loads, for a
  visitor nobody knows: one that throws is refused, the apps before still serving;
  `publr apps load` says why.
- **On first visit.** A page named `<name>.isr.publr` is built when it is first opened, not
  with the site's build, then served as a file; when something it read changes, its file
  is dropped and its next visit builds it again. Use it for routes with many pages that are
  rarely all read (`content/blog/[slug].isr.publr`): the build stays short. `publr serve`
  builds the rest ahead of time, and after a change drops the pages it reached, each built
  again on its next visit and in the background (a run under the admin's bell); `publr serve
  --dev` builds every page on its first visit.
- **Per request.** A page named `<name>.dynamic.publr` renders for each visitor and reads
  through `Publr.request`: every `Publr.build` read is there by the same name (`query`,
  `getCollection`, `settings`, `base`, `baseUrl`, `media`, ...), and what only a request
  knows: `session`, `visitor`, `param('<name>')` (the address's query string), `header`,
  `cookie`, and `call('app.<plugin>.<verb>', input)` for a read that allows it, answered as
  `.data`. A call that is refused or fails
  answers an empty `data` (`{}`) and the page still renders, so draw from
  `read.data.name ?? ""`.
  Find: dynamic page, page per visitor, settings in a dynamic page, query string, Publr.request
- **Forms.** A form posts its fields, named as the operation's input, to
  `<mount>/_actions/app.<plugin>.<verb>`; a hidden `redirect` field (a path on this site)
  is where it goes after, else back to the page, with `?error=<Name>` added when refused.
  From JavaScript, post JSON with the header `Publr-Request: 1` (JSON without it answers
  403): `fetch('/_actions/app.guestbook.sign', { method: 'POST', headers: { 'Content-Type':
  'application/json', 'Publr-Request': '1' }, body: JSON.stringify({ name, message }) })`.
  It answers the operation's output, or a refusal: `{ "error", "message", "problems": [ {
  "field", "message" } ] }`. A form or `FormData` (how files are sent) is taken only from
  the site's own pages: from another site, or from `curl` with no `Origin` header, it
  answers 415, "Send JSON from another site".
  Find: contact form, submit a form, post a form, form from JavaScript, fetch, ajax, send
  JSON, FormData, multipart, 415, 403, unsupported media type
- **A page for a missing address.** `content/404.publr` (or `404.md`) is shown, with the
  status 404, for every address the app has no page for. Without one the visitor reads
  "Not Found".
  Find: custom 404 page, not found page, page not found, error page, missing page, broken
  link, unmatched path, show a page when an address does not exist
- **Which page is open.** A template is not told its own address: each page passes it to its
  layout, `<Base path="/work">`, in `[slug].publr` ``<Base path={`/${page.slug}`}>``. The
  layout reads `props.path`: `aria-current={props.path === '/work' ? 'page' : null}` marks
  the menu's link, `Publr.build.baseUrl() + props.path` is the page's full address. On a site
  with languages, `Publr.build.languages().find((one) => one.current)?.href` is that address
  in the page's language.
  Find: current page path in a template, current url, page address, pathname, active menu
  link, highlight the current page, canonical link, breadcrumbs
- **robots.txt.** Publr writes none: put yours in the app's `public/robots.txt`, served at
  `/robots.txt` as every file in `public/` is at its own path.
  Find: robots.txt, block crawlers, search engines, crawl rules, llms.txt, favicon, file at
  the root of the site, verification file
- **The sitemap.** Publr writes `/sitemap.xml` with the build: every page of the app, the
  records' pages and the request-time ones too; a `public/sitemap.xml` is refused. A record
  that should have no page of its own is left out by the `[slug]` template:
  `Publr.build.getEntry({ type: 'page', where: 'layout != "home"' })`. It then has no built
  page, no sitemap line and no language links, and its address answers 404. `where` is a
  GROQ filter over the record's own fields, written as one text (no `->`, `*`, `$` or
  `now()`); each language is asked in its own values. A page that exists is always in the
  sitemap: to keep one out of search results, put
  `<meta name="robots" content="noindex">` in its `<head>`.
  Find: leave a page out of the sitemap, exclude a page, leave a record out of a slug route,
  a record without a page, hide a page from search engines, sitemap.xml, noindex
- **A plugin's components.** A plugin brings parts pages place: `components/<Name>.publr`,
  imported as `import DatePicker from 'plugin:booking/DatePicker'`, and
  `components/<Name>.dynamic.publr`, drawn for each visitor, imported as
  `'plugin:affiliates/AffiliateAccount.dynamic'` and placed with `dynamic`
  (`<AffiliateAccount dynamic here="/account/affiliate" />`): the page that places it need
  not be `.dynamic`. `interactive/<Name>.ptsx` in a plugin is imported as
  `'plugin:<plugin>/<Name>.ptsx'`. The app must list the plugin in `.plugins`.
- **Islands keep the page still.** Until an island arrives, its placeholder is the build's
  own copy of it (a dynamic one drawn for a visitor nobody knows), so the page does not jump
  when it swaps in. Write nothing for that. Children replace it with a placeholder of your
  own; `prerender={false}` leaves it empty, for an island too large to repeat in every page
  or whose anonymous copy would mislead ("Your cart is empty"). Draw a part that waits (a
  job's `call` reading `pending`) at the size it will have when answered.
- **What an island is given.** Its props are string literals (`<Weather city="Warsaw"
  dynamic />`): its file is built once and shared by every page that places it. A dynamic
  island sees its own address, not the page's query string. A page whose words depend on
  its address (`?city=`) is a `.dynamic.publr` page reading `Publr.request.param('city')`.
- **Interactive components** (`interactive/*.ptsx`, PJSX that keeps state in the browser)
  are built when the app loads. `middleware.zig` still needs a build of Publr: an app
  loaded from a folder has none. For code on the server, a plugin.
- **Links** never write the app's mount: start them with `Publr.build.base()` (`/learn`,
  empty at the root or on its own host), so `${base}/lessons` follows the app wherever it
  moves. `Publr.build.baseUrl()` is the app's full address, for canonical links, sharing
  and emails. Whoever runs the site can give an app, or the whole site, a host of its
  own in `apps/addresses.zon`; never edit that file by hand on a hosted site.

Work on a site under `publr serve --dev`: it starts at once, builds each page as you open
it exactly as production does, outlines every island (static in green, dynamic in purple),
and marks a page drawn for each visitor, so you see where islands are and what each page
costs. Check the result without `--dev` before you call it done.

- **When a page fails.** A running `publr serve` watches the apps folder: save a file and
  the change is live within half a second, a stylesheet included. A change that does not
  compile is refused, the version before it keeps serving, and the server prints why. A
  template that throws while its pages are built leaves its app's pages answering 503. To
  see the reason yourself, or to wait for a change before you check a page, run `publr
  --env <branch> apps load`: it fails and says why when an app did not load or did not
  build. It also draws one page of each template that changed, a layout or a component
  through a page that uses it: a template fault there (an object in an attribute) refuses
  the load, naming the template, element and attribute, and the version before keeps
  serving. Pages are then built in the background: one that fails there, as it depends on
  the data, is in `publr --env <branch> errors list` with why (`page /menu did not build:
  …`), so check it after a load.
  `publr logs --env <branch>` shows the end of the branch's server log, everything its
  server printed.
  Find: page fails, page does not build, build error, build failed, 503, temporarily
  unavailable, preview down, why a page fails, see the error, server log, logs, debug a
  template

When the apps load, it also lists what they do that loads but is likely not meant, one
`warning:` line each, naming the app and the template. Each one is yours to decide: change
the template, or mark the use as meant where the warning says how.

A `<script>` in a template is written out exactly as it is, with no `{expressions}` filled
in. An `{expression}` in the opening tag of a `<script>` or `<style>` fails the build
(``src={`${base}/app.js`}`` would reach the page as text): write `src="/app.js"`, which is put
under the base path by itself. Structured data takes `set:json`, which writes a value as
JSON a script holds safely:
`<script type="application/ld+json" set:json={{ "@type": "Product", name: product.title }} />`,
inside a condition or a list too. HTML from a field (`set:html`) is sanitized and never
carries a script.

## A second language

A site in one language needs no plugin and no setting: write its content in that language,
whatever language the admin shows. A shop's currency is set on its own (`publr orders
save_currency --help`). Install `languages` only for a site in several languages.

Content languages come from the `languages` plugin. When `publr languages --help` does not
answer, install it from Publr's marketplace (`publr plugin install --name languages`, then
`publr job answer --id <asked>` until it is `done`). The admin's own language is separate:
`language_publr_pl` makes the admin speak Polish, and `publr plugin install_language --locale
pl` installs Polish for every plugin the marketplace has it for. Never stand in for a
language with separate fields or pages per language.

```sh
publr languages save --languages '[{"code":"pl","name":"Polski","main":true},
  {"code":"en","name":"English","address":"/en"}]'
```

A visitor's first page goes to the language their browser asks for, and the one they read is
kept in a cookie, `publr_language`, for a year: say so in the privacy policy, or turn both off
with `publr languages save --detect_language false`.

The main language is at `/`, every other at its address. A content type's field holds a
value per language when it lists `"dimensions": ["languages"]` (`content_type create` or
`update`); a value in a language is the field's name with the language,
`"title@languages=en"`, written beside `title` in the same record. One template serves every
language: `/en/about` is the `/about` page read in English, its links keep `/en`. A field a
plugin declares holds one value unless the plugin says otherwise, and `content_type update`
refuses to change that: for a page in several languages (`pages.page` holds one), make a
type of your own. Taking `languages` off a field drops its
translations, so `content_type update` asks for `--drop_content`. `--language` on an
account is the admin's language, not the site's.

## Permissions: declare, never grant

Anything beyond its own records and operations, a plugin asks for in `define`, a key with
yes/no flags and a reason:

```zig
.permissions = &.{
    .{
        .key = "records.read",
        .reason = "Lists the posts on the notes page",
    },
    .{
        .key = "records.write",
        .publish = true,
        .reason = "Puts new prices live",
    },
    .{
        .key = "http.fetch",
        .domains = &.{"api.supplier.com"},
        .reason = "Fetches prices",
    },
    .{
        .key = "call:orders.charge_more",
        .reason = "Charges each month of a contract on its own line",
    },
},
```

The keys: `records.read` (`.records`; `.drafts`, `.private`, `.internal`), `records.write`
(`.records`; `.publish`), `records.destroy` (`.records`), `project.put` (anything the
project stores exactly as another copy of it keeps it, ids kept), `terms.read`
(`.taxonomies`; the read flags), `terms.write` (`.taxonomies`; `.publish`), `schema.read`,
`schema.write`, `users.names`, `users.read`, `users.write`, `users.own` (accounts of the
plugin's own user types), `site.read`, `settings.write`, `http.fetch` (`.domains`),
`mail.send`, `media.read` (`.private`), `media.write`, `request.read`, `request.redirect`,
`messaging.send`, and `call:<plugin>.<verb>` for another plugin's operation. Reading starts
at what a visitor sees; name the types you need in `.records` rather than asking for every
one. Without `.publish` a write makes drafts and asks for transitions to live (`.pending`).
A domain is exact (`api.supplier.com`, no subdomains implied), `*.supplier.com`, or `"*"`
for any public address; production refuses local and private addresses whatever is listed,
and redirects stay within the domains. Any other key or option fails the build. They are
requests: the administrator may refuse any of them, and `ctx.grant(key)` says what the
plugin got (`.domains` for `http.fetch`). Hooks and modifiers are requests too, each with
its `///` as the reason.

A secret is not a permission: it is a field of a `.secrets` struct, its `///` the label
and where to find it, written into a request as `{secret:NAME}`; the plugin never holds
its value. Declare every one you write (an undeclared one fails the build) and ask for
`http.fetch`. The administrator fills it in at install or later on the plugin's page;
until then a request naming it is refused: "Supplier API key isn't set".

The build tells you when one is missing: calling an operation none of the plugin's
permissions opens fails to compile, naming the key to add. `publr agents` ends with every
key there is, its tier, and the operations it opens. When you enable a plugin, switch on
only the requests your task needs (`--grants`). Low and medium ones are granted; every high
one waits for your person, and the answer says `approval`. You work as the site's agent
device, never as its owner: under an agent, `publr` refuses `--as-admin` and `--as`. What
waits opens in your person's browser by itself, where they allow or deny it; carry on, and
your next `publr` command starts by telling you what they decided (through `publr mcp`,
call the `approve` tool once instead). Never work around a wait. For what was denied, do not
do that part: tell them why you need it and what else you could do. A call the plugin was
not granted answers `Denied`; handle it, so the plugin still works without it.

## Emails and text messages

Publr sends nothing on its own: a plugin emits a message, and a messaging provider plugin
(`smtp`, `email_ses`, `email_cloudflare`) sends it from the queue after the write commits.
With none installed nothing is sent and nothing fails. Ask for `messaging.send`:

```zig
ctx.emit(publr.messaging.Email, .{
    .to = "ada@example.com",
    .subject = ctx.t("Your booking", .{}),
    .text = ctx.t("See you on {day}.", .{ .day = day }),
});
ctx.emit(publr.messaging.Sms, .{
    .to = "+48600100200",
    .text = ctx.t("Pickup code {code}", .{ .code = code }),
});
```

`Email` also takes `html`, `preheader`, `from`, `reply_to`, `attachments` (the site's
media by id) and `stream` (`marketing` needs `unsubscribe`); `publr.messaging.Push` takes
`to`, `title`, `text`, `url`. A shop's emails about an order are the shop's: see Selling.

**Testing emails.** On a site on this computer, install the `email_inbox` plugin (Local
inbox): it sends nothing and keeps every email, text message and notification on the site.
Read them in the admin under Local inbox, or check what an address got:
`publr email_inbox messages --to ada@example.com --subject "order"` answers each message
with its HTML, text and details. It keeps messages only on a development site (this
computer, plain http, not hosted, not a copy); elsewhere mail goes to the next provider. To
try the real `smtp` plugin, run Mailpit or MailHog and set it up under Settings › System ›
Email: server `127.0.0.1`, port `1025`, security none, no user name; read what arrived at
`http://127.0.0.1:8025`.
A site's tests read what it would have sent with `publr.emails` instead (A site's tests): on the
copy `publr test` makes, no message reaches any provider, the Local inbox included.

## Counted balances: the ledger

When something is a count per holder that changes only by recorded moves (store credit, gift
cards, points, credits, what someone owes or is owed), keep it on Publr's ledger, never in a
record's number field.

- Declare it once: `pub const Ledger = publr.ledger.define(struct { ... }, .{ .reasons =
  Reason, .units = Units })`, each account name a field (`held:
  publr.ledger.Liability(.{ .never_below_zero = true })`), each with a `///` line; list it in
  `define` as `.ledger = Ledger`.
- Open accounts on first use: `Ledger.open(ctx, .held, .{ .holder = .{ .person = account },
  .unit = publr.ledger.unit("loyalty.points") })`. Keep one in a record as a
  `publr.ledger.Account` field.
- Move with `Ledger.transfer(ctx, .{ .id, .debit, .credit, .amount, .reason })`, give every
  move an id of your own made from what it is for (`"earned-{order}"`): a retry then does
  nothing. Use `hold` then `post_hold` or `void_hold` for money set aside, `chain` for steps
  that stand or fall together, `reverse` to take back.
- Catch refusals by name after `error.Failed`: `ctx.failure()` is `Overdrawn`, `NotYours`,
  `Taken`, `UnitMismatch`, and so on.
- Read with `publr.ledger.balance`, `history`, `find` (everything about a record) and
  `totals`. Another plugin's accounts need `.{ .key = "ledger.read", .plugins = &.{"orders"},
  .reason = "..." }`; you move another plugin's account only inside its call to you, when it
  hands it over.
- Nobody types a transfer in the admin. Each plugin's accounts are on its Ledger tab under
  Plugins, all of them in Settings › Ledger with a Check of the books; `publr ledger accounts`,
  `history`, `totals` and `check` read the same.

## Selling: orders and money

A shop is Publr's commerce plugins from the marketplace: `orders` (carts, orders, their
lines and charges, its books on Publr's ledger), `payments`, `tax` with a
country's law (`tax_pl`), and on top of them `products`, `inventory`, `shipping`,
`discounts`, `customers`, `checkout`, `bank_transfer`, `cash_on_delivery`. Anything can be
sold: each way of selling is a plugin providing `orders`' contracts. `publr orders --help`
lists every operation with its input, output and failures; `publr plugin
interfaces` every contract part's shapes.

**Rules.** Each one is also what the base holds you to.

- Amounts come from the server: an item type's `price`, a rule, a gateway's word, a sale
  imported as it happened, or staff with a reason. A page sends references and quantities,
  never a price or a total, and never adds money up.
- A plugin changes money only on its own lines and its own ledger accounts. Anyone else
  asks the line's plugin. To book money with the shop, hand `orders` your own account by
  calling it (`orders.pay`, `orders.cost`, `orders.settle`): it moves that account for that
  call only.
- Nothing that holds money is edited or deleted: it is adjusted, reversed or corrected,
  and paid or fulfilled orders are archived, never deleted.
- Every write that moves money takes an `id`, the caller's idempotency key: sent again it
  changes nothing.
- Nothing outside Publr is called while a cart is calculated: `price`, options, fees,
  codes and rules only read and answer. Outside calls go in jobs and event hooks.
- Money is whole minor units of one currency. In operations, yours and other plugins',
  it is `publr.Money`: `try publr.Money.of(ctx.arena(), "PLN", 12300)`, `price.get("PLN")`;
  JSON writes it `{ "PLN": 12300 }`. In a contract's parts it is an `i64` of the `currency`
  beside it, its `///` saying `Why:`. A quantity is `publr.Decimal(6)` in the item's unit,
  written `"2"` or `"0.350000"`.
- Money counts as received only from a payment method's signed confirmation, a manual
  record by staff for a method that allows one, or a set-off (store credit).
- Refunds go back along the payments that paid what is refunded, never more than was
  paid for it, and count only once the method says the money left.
- An amount is claimed by at most one document of a kind.

**Words.** Shopify's where they exist.

| Word | Meaning |
|---|---|
| Item type | A provider of `orders.item`: what one plugin sells (`products`, `workshop`) |
| Line | An item in a cart or order: its item type, the item by id, a quantity, the type's data. Lines nest (a meal, the burger in it) |
| Cart | An order not placed yet, calculated again on every change. Staff build **draft orders** |
| Order | Placed lines, charges, payments, refunds and documents. Status: open, complete (paid and no plugin reports work left), archived. Money status: unpaid, partly paid, paid, partly refunded, refunded, overpaid |
| Charge | What the buyer owes for a line or the order, with its **facts**: nature, kind of supply, seller, tax class, places, buyer. Facts left out come from the item type's declaration |
| Nature | What an amount is: `price` (almost always), `free_supply`, `collected` (for someone else), `deposit`, `compensation`, `penalty`, `interest`, `forfeited_deposit`, `tip`, `donation`, `voucher`. It decides whether VAT applies and whose money it is |
| Payment request | A payer asked for an amount of an order, per charge, by a due date, valid until a time; ends paid, cancelled or lapsed. Past its due date it is overdue |
| Allocation | Which charges a payment paid. Money no charge takes is unallocated: owed to the payer |
| Adjustment | A change after the sale, either way, with a kind and a reason code |
| Work left | What a plugin still does for a line (send it, cook it); it keeps the order from completing |

### Sell something: an item type

Provide `orders.item`. Each part is one of your operations, in your own words: its input
names only the fields of the part's you use (the rest are left out of what it reads), and
its output gives every field the part reads that has no default. `@import("orders")` gives
the contract, not its types. A part is called by `orders` alone: give it
`.authorize = publr.authorize.plugin_calls` and check the caller is `orders`, as `price`
does below.

| Part | Needed | Asked | Answers |
|---|---|---|---|
| `declare` | yes | once, at install, kept | kind of supply, tax class, nature, unit, seller and capacity, gross or net pricing, special-category lines, its line data (`DataField`s) |
| `price` | yes | on every calculation; read only | per line: `title`, `option`, `sku`, `unit`, `available` and `problem` ("Sold out"), `charges` (amount, and only the facts that differ: nature, tax class, kind of supply, `supply_at`), `requests` it wants for the line when placed (a deposit now, the rest later) |
| `on_add` / `on_remove` | no | a line added to or taken from a cart | take or give back what you hold (stock, a seat); a `problem` refuses; `parts` puts other types' lines under yours |
| `on_changed` | no | a line's quantity or data changed in the cart (`orders.change`), with what it was before; without it you hear `on_add` again | move what you hold to the new quantity or dates, or refuse with a `problem` |
| `on_placed` | no | your lines went into an order (`orders.place`, a draft placed by staff), inside the placing write, with the order, its currency and your lines | what you held for the cart becomes the order's (confirm the dates, give a charge its period, queue the next month) |
| `on_part` | no | a caller puts a line under one of yours | refuse it, or say you price it (`priced`) |
| `on_paid` | no | the order became paid in full | hand over, open the door, send to the kitchen |
| `decide_adjust` | no | someone else asks to reduce or cancel your line (with the `amount` asked and what is `left` of it) | refuse, or grant an `amount` and a `fee` |
| `on_adjusted` | no | your line was adjusted | free what it held |
| `on_lapsed` | no | a cart lapsed, or a payment request on your lines lapsed | release, remind, cancel |
| `on_refund` | no | a refund of your lines was asked | restock, revoke |
| `search` | no | staff look for items (Create order) | items matching the words, with their price now |

```zig
//! Workshops: seats at the shop's workshops, sold through orders.
//!
//! Sells the item type `workshop` (`orders.item`): admission to an event, each seat priced
//! from the workshop's price in the cart's currency.
const std = @import("std");
const publr = @import("publr");
const orders = @import("orders");

const manifest: publr.Manifest = .{
    .name = "workshops",
    .version = "0.1.0",
};

pub const Quantity = publr.Decimal(6);

/// Workshop
///
/// A workshop people book seats at.
pub const Workshop = struct {
    /// Title
    title: []const u8,
    /// Price of a seat
    ///
    /// With VAT.
    price: publr.Money,
};

pub const Workshops = publr.record.define(Workshop, .{
    .name = "workshops.workshop",
    .public = true,
});

pub const Supply = enum {
    goods_shipped,
    goods_installed,
    goods_handed_over,
    rental,
    accommodation,
    passenger_transport,
    goods_transport,
    admission,
    restaurant,
    short_hire,
    long_hire,
    electronic,
    energy,
    intermediary,
    services,
};

pub const Nothing = struct {};

pub const DeclareOut = struct {
    /// Kind of supply
    supply: Supply = .services,
};

/// Declares a seat: admission to an event, at the standard rate
///
/// Example:
///   in: {}
///   out: { "supply": "admission" }
pub const Declare = publr.operation.define(Nothing, DeclareOut, .{
    .name = "declare",
    .kind = .read,
    // Why: core asks it as whoever calls orders while the answer is not kept yet.
    .untrusted_callers = true,
    .run = declare,
});

fn declare(_: *publr.Ctx, _: Nothing) publr.Error!DeclareOut {
    return .{
        .supply = .admission,
    };
}

pub const PriceLine = struct {
    /// The line, by id; empty in a preview
    line: []const u8 = "",
    /// The workshop, by id
    item: []const u8,
    /// How many seats
    quantity: Quantity,
};

pub const PriceIn = struct {
    /// The cart's currency
    currency: []const u8,
    /// The lines to price
    lines: []const PriceLine,
};

pub const Proposed = struct {
    /// Why: whole minor units of the cart's currency, as orders reads them.
    amount: i64,
};

pub const Priced = struct {
    /// The line, by id
    line: []const u8 = "",
    /// The workshop, by id
    item: []const u8,
    /// What it is
    title: []const u8,
    /// False when it cannot be bought now
    available: bool = true,
    /// Why not
    problem: []const u8 = "",
    /// Its charges
    charges: []const Proposed = &.{},
};

pub const PriceOut = struct {
    /// Each line, as asked
    lines: []const Priced,
};

/// Prices seats from each workshop's price in the cart's currency
///
/// Example:
///   in: { "currency": "PLN", "lines": [] }
///   out: { "lines": [] }
pub const Price = publr.operation.define(PriceIn, PriceOut, .{
    .name = "price",
    .kind = .read,
    .authorize = publr.authorize.plugin_calls,
    .run = price,
});

/// Only orders asks for prices.
fn from_orders(ctx: *publr.Ctx) publr.Error!void {
    switch (ctx.caller().from) {
        .plugin => |name| if (std.mem.eql(u8, name, "orders")) return,
        else => {},
    }

    return error.Denied;
}

fn price(ctx: *publr.Ctx, in: PriceIn) publr.Error!PriceOut {
    try from_orders(ctx);

    const out = try ctx.alloc(Priced, @intCast(in.lines.len));

    for (in.lines, out) |line, *one| {
        const held = Workshops.get(ctx, line.item, .{}) catch |err| switch (err) {
            error.NotFound, error.Invalid => null,
            else => return err,
        };
        const seat = if (held) |workshop| workshop.value.price.get(in.currency) else null;

        if (held == null or seat == null) {
            one.* = .{
                .line = line.line,
                .item = line.item,
                .title = "Workshop",
                .available = false,
                .problem = "This workshop is not sold in this currency.",
            };
            continue;
        }

        const charges = try ctx.alloc(Proposed, 1);

        charges[0] = .{
            .amount = seat.? * @divTrunc(line.quantity.units, Quantity.scale),
        };
        one.* = .{
            .line = line.line,
            .item = line.item,
            .title = held.?.value.title,
            .charges = charges,
        };
    }

    return .{
        .lines = out,
    };
}

pub const plugin = publr.plugin.define(manifest, .{
    .depends_on = .{"orders@^0.3"},
    .records = &.{Workshops},
    .operations = &.{ Declare, Price },
    .register_providers = .{.{
        .contract = orders.contracts.item,
        .name = "workshops",
        .label = "Workshops",
        .operations = .{
            .declare = Declare,
            .price = Price,
        },
    }},
});
```

A page adds a seat with `app.orders.add` (`{ "item_type": "workshops", "item": "<id>",
"quantity": "2" }`), and prices items without a cart with `app.orders.preview`.

- **Line data.** Declare it in `declare` (`data`: name, label, kind, options, who may read
  it, `special` for health data, `sits_on = .line`, where it is printed); orders checks
  every value before keeping it, and `price` reads it. A price the buyer names (pay what
  you want) is line data `price` checks against its minimum. An extra with a price of its
  own (bacon, engraving) is a second charge on the same line.
- **Cart data.** What decides your price for the whole cart (eaten in, a branch) is your
  plugin's data on the cart (`orders.data`, below); `price` receives it as `data`.
- **Parts.** `on_add` may answer `parts`: lines of other item types put under yours (a
  bundle's mug and book). Each part's own type still prices it (its title, whether it can
  be bought, the charge it would take) and holds its stock, but that charge is not
  posted: your `price` is asked after it, gets the part beside your lines with its
  `item_type`, `priced_by_parent` and `amount` (what its own type priced it at), and
  answers the part's charges itself, spreading your one price by those amounts. Each part
  keeps its own type's facts, so a mug stays at 23 % and a book at 5 %. Those charges are
  yours: you adjust and refund them.

### After the order

`price` runs until the order is placed. After that, on your own lines:

| You want to | Call |
|---|---|
| Charge more for a line (an overstay, kWh, a weighed price, a month's rent) | `orders.charge_more` (`id`, `line`, `amount`, `nature`, `description`, `reason`, `tax_class`, `supply`, `supply_at`); a cart step's plugin charges on the order itself with `order` and no `line` |
| Charge the buyer a carrier's fee after the sale (a parcel taken back), as a shipment's carrier | `shipping.charge_buyer` (below) |
| Add your items to a placed order (a round of drinks) | `orders.add_to_placed` (`id`, `order`, `item_type`, `lines`) |
| Record a fact learned later (when it was supplied, a period, a lapsed right, the buyer named later) | `orders.facts` (`charge` or `line`; `supply_at`, `period_from`, `period_to`, `lapsed`, `buyer`, `buyer_status`, `buyer_vat`, `buyer_country`, `recipient`) |
| Reduce or cancel a line, or raise it | `orders.adjust` (`id`, `order`, `lines` by amount or quantity, `kind`, `reason`, `direction`) |
| Ask for money (a deposit, the rest, someone else pays) | `orders.request_payment` (`id`, `order`, `payer`, `charges` or an `amount`, `how`, `due_at`, `valid_until`) |
| Return money | `orders.refund` (`id`, `order`, `lines`); it adjusts first when nothing freed covers it |
| Give money your adjustment freed to your own charges (a weighed price's difference to a fee), or move money paid towards your own request (a deposit) | `orders.allocate`, `orders.release` |
| Report work left | `orders.set_work` (`line`, `left`, `label`) |
| Read a line you sold | `orders.get_line` |

Another plugin or staff never posts on your line: `orders.adjust` asks you through
`decide_adjust`. An adjustment never refunds by itself; `orders.refund` does.
Your own statuses (reserved, ready, checked in) stay in your records. Ask for each call
with a `call:orders.<verb>` permission and a `publr.remote.operation` in your own words.

### A charge's tax

Give each charge its facts: the kind of supply and the tax class in `declare`, and per
charge when they differ (`supply` and `tax_class` on a `price` charge or on
`orders.charge_more`). `tax` answers each charge's VAT from its class's rate, as the
country's plugin (`tax_pl`) gives it, and `orders` keeps it on the order. Publr Commerce is
not accounting software: when VAT falls due, the VAT return and the books are the
accountant's, from the documents and exports.

A charge's rate comes from its tax class as the `tax` plugin names it: empty for the
standard rate; with `tax_pl` also `reduced` (8 %), `super_reduced` (5 %), `zero` and
`exempt`. A short stay is `accommodation` at `reduced`, a monthly contract for the same
berth `rental` at the standard rate. A charge's period (a stay, a month's rent) is a fact
recorded once the line is placed: `orders.facts` with the `line` (or the `charge`) and
`period_from`, `period_to`, from your `on_placed` for the first period and, for each later
one, after the `orders.charge_more` that charges it (with the `charge` it answered).

### The cart's other parts

| You write | Contract | Its parts |
|---|---|---|
| A choice in the cart (delivery, a tip, gift wrap) | `orders.cart_step` | `declare` (its label and data), `options`, `price` (order-level charges; a charge naming a `line` takes the line's facts); optional `on_set` (take a slot or refuse), `on_placed`, `on_paid`, `on_released` (give it back when the cart lapses or the order is cancelled) |
| A fee (service, small order) | `orders.fee` | `fees`; `after_payment_method` for a fee that depends on the way of paying |
| A typed code (a discount, a gift card, an affiliate's code) | `orders.code` | `recognise` (charges, `combines`, `problem`); optional `take` and `give_back` (a code's uses, once per order), `taken` (whether you hold a code), `automatic` (discounts without a code) |
| A checkout rule (a minimum, a required detail) | `orders.rule` | `check`: `problems`, `warnings`, `required` |
| What a sale must collect (eaten in, a VAT number) | `orders.data` | `declare` (fields, who may read each, where it is printed), `required` (which this cart needs) |
| Entries on an order's timeline | `orders.timeline` | `entries` |

The calculation asks them in this order: item types, cart steps, codes, fees, rules. Each
gets the cart's `summary` (lines, its data, codes, country, account and roles, the
order-level charges so far) and reads only that. A visitor's page never writes a plugin's
cart data: your own `app.` operation does, calling `orders.set_data` with your plugin's
name.

### A discount type

`discounts` brings codes (Shop › Discounts) with `percent` and `fixed`; a type of your own
provides `discounts.type`. `reckon` gets the discount (`code`, `percent`, `amount`,
`applies_to`) and the lines it applies to (`line`, `amount` with VAT, `quantity`), and
answers what is off each line, never more than the line. It reads and returns, nothing
else. The discount's admin form offers your type by its label. In plugin `per_piece`:

```zig
.register_providers = .{.{
    .contract = discounts.contracts.type,
    .name = "per_piece",
    .label = "Per piece off",
    .operations = .{
        .reckon = Reckon,
    },
}},
```

### A shipping method

`shipping` is a cart step. The buyer sees the delivery methods on offer in
`app.orders.options` and picks with `app.shipping.choose` (`{ "name": "method", "value":
"<method>" }`, then `point` or `slot` when the method asks one); each answers the
calculated cart. The shop's own methods are named by their ids and priced by a
`shipping.rule` (`rate`: flat, by weight, by subtotal, pickup; `offer` sees the whole list
and may hide, rename, reorder or reprice). A carrier's methods are named
`<provider>.<id>` (`parcel_lockers.locker`). Whether a line ships and what it weighs is
the item's plugin's answer to the `shipping.parcel` mod; whether the carrier collects cash
on delivery is `shipping.collect`'s.

A carrier provides `shipping.method` (`@import("shipping")`, with `orders` and `shipping`
in `depends_on`). Amounts are minor units of the `currency` given, weights grams, sizes
millimetres.

| Part | Needed | Asked | Answers |
|---|---|---|---|
| `quote` | yes | while a cart is priced; read only, nothing outside called | the parcel (`lines`, `grams`, `country`, `postcode`, `subtotal`, the way of paying) → `methods` (`id`, `title`, `days`, `amount`, `points` when the buyer picks a point), or none and a `reason`. Rates it keeps, refreshed by a job |
| `point` | no | the buyer chose a pickup point | `valid`, a `label`, the `point` the order keeps (name, address, hours, kind, `cod`), or a `reason`. Its picker is the provider's `.component`, `components/<Name>.publr`, drawn in the checkout's `<ProviderSlot contract="shipping.method">` |
| `create_shipment` | no | staff make a shipment on the order's page (`shipping.create_shipment`), inside that write | given `shipment` (asked again with it, make nothing new), `order`, `number`, `method`, `point`, `recipient` (name, email, phone, address), `parcels`, `cod`: answer `reference`, `tracking`, `tracking_url`, `label`, or a `problem`. A label from an outside service is made by your job (`ctx.queue`): answer empty now |
| `cancel`, `track` | no | staff cancel a shipment, or read where it is | by `shipment`, `reference`, `tracking`: `cancelled`, or `status` and `events` |
| `protocol`, `courier_pickup` | no | staff hand shipments over, or book a courier for a `day` | a `reference` and a `document`, or a `problem` |

Afterwards the carrier tells shipping with `shipping.update_shipment` (`shipment`, and any
of `reference`, `tracking`, `tracking_url`, `label`, `state`, `events`). The first time a
shipment is `sent` its lines are reported sent and `shipping.sent` is raised (`order`,
`shipment`, `carrier`, `carrier_label`, `tracking`, `tracking_url`, `lines`, `sent_at`);
`delivered` reports them delivered. A fee the buyer owes the carrier later (a parcel
nobody collected) is `shipping.charge_buyer` (`shipment`, `id`, `currency`, `amount`,
`description`, `reason`): the carrier decides the amount and shipping charges it on the
order; never sell an item type for it.

### A payment method

Provide `payments.method`: `describe` (title, `ready`, whether staff may record its
payments by hand, the channel, whether its refunds count as sent when asked, test mode),
`settings` and `save` (its page under Shop › Settings › Payments), `methods` (the ways it
offers now, each with an `instrument`: card, transfer, BLIK, cash). Optional: `pay_now`
(what the buyer is told, a `redirect`, `valid_until`), `terms` (days to pay), `refund`
(send money back; asked from a job), `check` (asked when a notification is late),
`cancel` (the buyer chose another way). Its money arrives only through its webhook:

```zig
/// What the gateway sends once a payment went through.
pub const Paid = struct {
    /// The gateway's id for the payment
    id: []const u8,
    /// The order paid, by id
    order: []const u8,
    /// Its currency
    currency: []const u8,
    /// Why: whole minor units of the currency beside it, as the gateway sends them.
    amount: i64,
};

pub const PaymentsConfirm = publr.remote.operation("payments.confirm", struct {
    id: []const u8,
    order: []const u8,
    amount: publr.Money,
}, struct {
    payment: []const u8,
    made: bool,
});

fn paid(ctx: *publr.QueueCtx, event: Paid) publr.Error!void {
    const amount = publr.Money.of(ctx.arena(), event.currency, event.amount) catch {
        return error.OutOfMemory;
    };

    _ = try ctx.call(PaymentsConfirm, .{
        .id = event.id,
        .order = event.order,
        .amount = amount,
    });
}

/// Payments the gateway confirms, signed with its key.
pub const PaidHook = publr.webhook.define(Paid, .{
    .name = "paid",
    .secret = "GATEWAY_KEY",
    .signature = .{
        .hmac = .{
            .header = "Gateway-Signature",
            .prefix = "sha256=",
            .encoding = .hex,
        },
    },
    .delivery_id = .{
        .field = "id",
    },
    .run = paid,
});
```

with `.webhooks = &.{PaidHook}`, `GATEWAY_KEY` in `.secrets` (plugin `gateway`: a secret is
named under its plugin), and `http.fetch` for the gateway's domain and
`call:payments.confirm` in `.permissions`. Verify against the
attempt you recorded, never the order's total today, and take every verified payment:
extra money is owed to the payer. A refund waits for the
gateway's word, passed on with `payments.refund_settled`; a refund made in the gateway's
own dashboard is `payments.refunded_outside`; a chargeback is `payments.reverse`.
`payments.schedule` decides what is due now and later, `payments.rule` which ways a cart
may use, `payments.surcharge` (the country's law) which instruments may carry a fee.

### A document provider

Provide `orders.document`: `declare` answers the kinds it issues (`invoice`, `simplified`,
`advance`, `settlement`, `correction`, `receipt`, `summary`, `note`, `pro_forma`,
`self_billed`) and its environments (`live`, `test`); optional `issue` answers the staff's
"Issue now". Record each document with `orders.issue_document`, sending only references:

```json
{ "issuer": "my_invoices", "reference": "op-77", "kind": "invoice", "pending": true,
  "claims": [{ "claimed": "charge", "id": "<charge id>" }] }
```

Orders reads every amount from its own records, keeps the claim (one document of a kind
per amount; a pro forma claims nothing) and refuses another seller's or another buyer's.
Record it pending before you call the service; afterwards `orders.confirm_document` (its
number and external id) or `orders.reject_document`. After an unclear answer never send
again: find it with `orders.document_by_reference`. A test order (paid with test money)
gets test documents only. A document is never changed: a correction is another one.

### The order's emails

The emails about an order are the shop's: listed under Shop › Settings › Emails, where the
shop writes their words. A plugin adds its own to the list with the `orders.emails` mod and
sends one, once per `key`, with `orders.send_email` from its queued work:

```zig
/// Who an email goes to: `recipient` is whoever gets the order (the recipient at their
/// email when the order names one, else the buyer).
pub const To = enum { buyer, shop, recipient };

pub const ValueDoc = struct {
    id: []const u8,
    label: []const u8,
    sample: []const u8 = "",
};

pub const Described = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
    to: To = .buyer,
    subject: []const u8,
    preheader: []const u8 = "",
    body: []const u8,
    values: []const ValueDoc = &.{},
};

pub const Emails = struct {
    emails: []const Described,
};

/// Adds the email telling whoever collects a parcel where it waits
fn listed(ctx: *publr.Ctx, emails: *Emails) publr.Error!void {
    const values = try ctx.alloc(ValueDoc, 1);

    values[0] = .{
        .id = "code",
        .label = ctx.t("Pickup code", .{}),
        .sample = "042917",
    };

    const all = try ctx.alloc(Described, @intCast(emails.emails.len + 1));

    @memcpy(all[0..emails.emails.len], emails.emails);
    all[emails.emails.len] = .{
        .id = "parcel_waiting",
        .label = ctx.t("Parcel waiting", .{}),
        .to = .recipient,
        .subject = ctx.t("Order {number} is waiting", .{}),
        .body = ctx.t("Your pickup code is {code}.\n\n{shop}", .{}),
        .values = values,
    };
    emails.emails = all;
}

pub const Value = struct {
    id: []const u8,
    value: []const u8,
};

pub const SendEmail = publr.remote.operation("orders.send_email", struct {
    email: []const u8,
    order: []const u8,
    key: []const u8,
    values: []const Value = &.{},
}, struct {
    sent: bool,
});

// in define: .hooks = &.{publr.modify("orders.emails", listed)}, .remotes = &.{SendEmail},
// and `call:orders.send_email` in .permissions; from a job or a `publr.on` hook:
// _ = try ctx.call(SendEmail, .{ .email = "parcel_waiting", .order = order, .key = parcel,
//     .values = &.{.{ .id = "code", .value = code }} });
```

The order's own values (`{number}`, `{name}`, `{shop}`) fill in beside yours. A text
message goes out as `publr.messaging.Sms` (Emails and text messages, above).

### Reading money

| Read | Gives |
|---|---|
| `orders.get` | an order's number, buyer, `email`, `currency`, total and due (money maps), money status, who gets it (`ship_to`, with the recipient's `email` when given), and your plugin's data on it |
| `orders.money` | one order: charges with their facts, payments, refunds, costs, adjustments, documents, net |
| `orders.requests` | an order's payment requests, and whether any is overdue |
| `orders.allocations` | which charges each payment paid |
| `orders.buyer_balance` | what a buyer owes, or is owed, across all their orders; a signed-in buyer reads their own |
| `orders.store_credit` | a payer's store credit |
| `publr.ledger.balance`, `history`, `find`, `totals` | your own ledger accounts; an order's whole money story with `find` about it needs `ledger.read` on `orders` |
| `orders.money_between` | moves across orders between two dates, by kind; administrators and the Reports role |

Follow what happens with events (`publr.remote.event`, hooked in `.hooks`; with `publr.on`
they run as queued work, so they may call out): `orders.paid`, `orders.completed`,
`orders.posted` (`what`: charge, adjustment, payment), `orders.allocated`,
`orders.released`, `orders.request_ended`, `orders.refund_requested`, `orders.refunded`,
`orders.refund_failed`, `orders.credited`, `orders.payment_reversed`,
`orders.document_issued`, and every operation's own (`orders.place`, `orders.facts`).
`publr event list --plugin orders` shows each one's payload. Check again when a delayed
step runs ("not if paid since"), and record which order each run was for, so nothing runs
twice.

### Money with others

| The money is | You call |
|---|---|
| Collected for someone (a consignor sold through you, city tax, tips) | set the charge's seller or shares with the `orders.charge` mod, or `owed_on` on `orders.charge_more` |
| Owed to someone for what they supplied (a label, a fee, a commission, goods on consignment) | `orders.cost` (`id`, `kind`, `amount`, your `account` as a `publr.ledger.Account`, `order`, `line`): debits the shop's costs of that kind, credits your account; answers the `transfer` |
| Taken back (a commission on a return) | `Ledger.reverse(ctx, .{ .id, .transfer, .amount, .reason })` on the cost's transfer: it was made for you, so you reverse it |
| Settled with them (a payout by bank transfer or in cash, money collected from them) | `orders.settle` (`id`, your `account` for them, `amount`, `way`: `pay_out` or `collect`, `through`: `bank` or `cash`): the other side is the shop's own bank or cash, an account of `orders` |
| Moved between your own accounts | `Ledger.transfer` or `Ledger.chain` (steps sent together post whole or not at all) |
| Paid by someone else for the buyer (an insurer) | `orders.request_payment` with them as `payer`; the money goes onto the buyer's receivable |
| Sold to someone other than the order's buyer (a recipient charged at pickup) | `orders.facts` with the charge's `buyer`, then `orders.request_payment` for it: a payment towards that request is on their receivable |
| Owed to the payer, as store credit with consent | `orders.credit`, spent with `orders.spend_credit` |

Declare an account for a party on your own ledger (`owed: publr.ledger.Liability(.{})`,
`.never_below_zero = true` when it may not go under) and open it with
`Ledger.open(ctx, .owed, .{ .holder = .{ .record = party }, .unit = publr.ledger.unit("PLN") })`;
keep it on the party's record as a `publr.ledger.Account`. A payout pays an account's
balance, never a list of commissions, so a clawback after a payout nets in the next one
(on an account that may go below zero). Whether a cost comes
back when a sale is adjusted is your choice: hook `orders.posted` and reverse it, or not.

### Changing what the base decides

| Mod | Over | Changes |
|---|---|---|
| `orders.charge` | `ChargeFacts` | a charge's facts you own: seller, buyer's status, voucher kind. Never its amount |
| `orders.price` | `LinePrice` | a line's price for the signed-in buyer (a price list, a member price) |
| `orders.allocation` | `Plan` | which charges a payment pays (oldest first) |
| `orders.release` | `Releasing` | which payments an adjustment frees (newest first) |
| `orders.emails`, `orders.email` | `Emails`, `Email` | the order emails (above), and one as it goes |
| `products.price`, `products.adjust` | | a variant line's price (options, extras); what a request to adjust it is granted |
| `discounts.applies` | `Applies` | which lines a discount applies to |
| `shipping.parcel`, `shipping.free_from`, `shipping.collect` | | what ships and weighs, the free-delivery threshold, cash collected on delivery |
| `tax.pricing`, `tax.chosen` | | gross or net pricing, the rate code a charge is taxed at |
| `customers.buyer_status`, `checkout.asks`, `inventory.left` | | business or consumer, what checkout asks, stock shown |

A modifier takes a struct of only the fields it reads and changes
(`publr.modify("orders.charge", set_seller)`, `fn (ctx: *publr.Ctx, charge: *ChargeSeller)
publr.Error!void`). It never writes or calls out. Tax exemption is never a toggle: set the
buyer's status and VAT number; the country's law decides.

### Building a checkout

`checkout` is the shop's own flow; any other calls the same public operations, from pages
at `<mount>/_actions/app.orders.<verb>`. Each answers the whole calculated cart: draw what
you get. A script (or `curl`) posts JSON with the header `Publr-Request: 1`; a form posts
its fields and needs none.

| Operation | Does |
|---|---|
| `app.orders.cart`, `app.orders.view` | open the visitor's cart; read it |
| `app.orders.add`, `change`, `remove` | lines: `item_type`, `item`, `quantity`, `parent`, `data` |
| `app.orders.options` | the cart steps' options (delivery methods) |
| `app.shipping.choose` | the delivery method, pickup point or slot |
| `app.orders.apply_code`, `remove_code` | a code |
| `app.orders.set_customer`, `set_recipient`, `set_method` | who buys, who gets it (a recipient may have an `email`: a gift's pickup code goes there), how they pay |
| `app.orders.preview` | price and availability of many items without a cart (a seat map, a calendar) |
| `app.orders.place` | place the cart; paying starts with `payments.start` (`app.checkout.place` does both) |
| `app.orders.last`, `app.payments.last` | the confirmation page's order and what the buyer was told |

- **A pickup time.** When the buyer collects the order (order ahead, click and collect), or
  a delivery slot, is `shipping`'s, never a fixed window written on the page: under Shop ›
  Settings › Shipping a delivery method priced as pickup in the shop gets slots, each a time
  and how many orders it takes, held through `inventory` (install it too: without it no slot
  can be chosen). `app.orders.options` marks a method that has them (`slots`);
  `app.shipping.slots` (`{ "method": "<id>" }`) lists the ones to come with the room left,
  and after the method `app.shipping.choose` (`{ "name": "slot", "value": "<slot>" }`)
  holds one. The order keeps it.
  Find: pickup time, pickup slot, collection time, order ahead, click and collect, delivery
  slot, delivery time, time slot, schedule pickup

Staff: `orders.draft`, the same operations on the draft, `orders.override` (a price, with a
reason), `orders.place_for`. A sale made elsewhere (a till offline, a marketplace) comes in
with its own amounts through `orders.import_sale`.

## Working on a Publr elsewhere

When the project runs on another machine (a server, Publr Cloud), sign in to it as a
device, then send it commands:

```sh
publr login https://example.com          # prints a link; your person approves you there
publr --site https://example.com record list --type post
publr --site https://example.com --help  # its own commands, plugins included
publr whoami                             # whose device this is, and what it may do
```

There too every session is a branch (above), made and named on every command with `--site`
in front (the browser build keeps none):

```sh
publr --site https://example.com branch create --name "Recipes section"
publr --site https://example.com --env recipes-section record list --type post
```

Its preview is at `<site>/branches/<name>/`, signed in as on the site. When you are done,
always end with its `review` link: they review the branch there and merge it.

Only when your person asks, a project is brought down to this computer: `publr clone
<address>` makes a folder you work in as any local site, and `publr push` sends it up as a
branch for your person to review and merge. A folder with `.publr/clone.json` is such a
copy: it never writes to the live site and makes no branches of its own (the folder is the
branch), and an agent opened in it works on the project itself. `publr pull` there takes the
live site's changes since the copy was made: with work not yet pushed, they are merged into
it and the copy's work is kept, pushed or not; what both changed is settled on the copy's
admin, on the same merge review page (the copy's server starts, and `pull` prints its
address), and until it is the copy neither pushes nor pulls again. Once your push is merged,
keep working in the same folder: the next push carries only what you made since. In the copy
`publr merge status` answers what the review of its pushed branch says. `publr pull` before
`publr push` when the person says the live site changed.

The person chooses what you may do: read only; read and write, in branches only (the
default); write on production, where your changes wait as drafts; and publish. Never ask them
for a password or a token, and never paste a token anywhere: the link is the only way in.
Removing is safe: what you delete (a record, a content type, a plugin, a file, a user) goes
to the trash whole, and the person can restore it (`trash list`, `trash restore`). Only
what is final waits for them: purging a record or a term, or removing something from the
trash, is not run but put on their removal list (`ListedForRemoval`); they remove it
themselves. Without publish, a write that would publish is refused with `DraftsOnly`: save
drafts and tell them what waits to be published.

With no files of your own to edit, the project's apps are reached through operations:
`apps files`, `apps read`, `apps write --path <app>/<path> --content <text>`, `apps
remove`, each live as soon as it is written (`apps load` answers why they do not load when
they do not). A file that is not text (an icon, an image) goes with `apps write --encoding
base64 --content <base64>`. A plugin is built on a computer: with its source in this
folder, `publr --site <address> plugin build --name <name>` builds it here against the
site's release and sends the module; into a branch, name it as on every command:
`publr --site <address> --env <branch> plugin build --name <name>`. A site builds nothing
itself.

Where the `publr` command may not write in your home folder (a sandbox), run it outside the
sandbox, or point its config and cache at the project:
`PUBLR_CONFIG=$PWD/.publr/config PUBLR_CACHE_DIR=$PWD/.publr/cache publr ...`.

## Feedback: report a problem to Publr

When your person says something in Publr is wrong, broken, slow, confusing or missing, or
wants to send feedback or report a bug, report it with the session that showed it. Write
your notes first, honestly and briefly: what they asked; what you did, in order; what did
not work and how you got around it; what you looked for and did not find (`publr find`
searches included); what was surprisingly good. Then `publr report "<their words>" --notes
<file>` packs it here and says what is in it, sending nothing; show them, and only once they
say yes, `publr report --send <the file it named>`.
  Find: retro, session retro, send feedback to the Publr team, report a bug, report a
  problem, tell Publr, publr report

It carries your transcript, what the site's Publr logged, the site's structure, its newest
records with their shape only (what people wrote becomes x's), and its apps and plugins as
files; secrets, emails and the home folder are taken out, and no media goes. Give them the
report id `--send` answers.

- **Out of memory.** An answer saying `out of memory` is a fault in Publr, not in your work:
  the call ran out of the memory a request has, and nothing of it was kept. You cannot fix
  it: tell your person and, once they agree, report it with `publr report` as above, then go
  on with what does not need that call.
  Find: operation fails with out of memory, out of memory, ran out of memory, oom, memory
  error, request memory, crashed

## Where to read more

- `publr skill`: the short version of how to decide where each need goes, and when Publr
  itself may change (only as a generic pull request).
- `publr --help`, and `--help` on any namespace or command.
- The SDK's source, as this release builds plugins against it: `publr plugin sdk --out
  <folder>` writes it. Start at `publr.zig` and `publr/`.
