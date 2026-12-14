# Changing Publr safely for updates

What a change to Publr must do so every site updates. What an update does for the people
who run a site is in [Updates](../updates.md).

**A change to the database's shape is a migration.** Write it in
`src/lib/db/migrations/unreleased.zig` (`zig build migration-draft` starts one from the
schema's changes since the last release) and list it in `src/lib/db/migrations.zig`. A
migration:

- says everything itself in SQL and plain Zig: never `schema.sql`, never today's code, so it
  does the same when a release years later runs it;
- checks before it acts (`db.schema.has_column`), so it may run again: while unreleased, a
  development database runs it again whenever the file changes;
- declares `pub const one_way = true` when it drops, renames, retypes or rewrites what
  people made; only a major may ship one, and that data is exported first. What Publr works out
  from the content (a search table) may be replaced by any minor, filled again as it runs;
- never changes once released, and is never removed.

Plugins have no migrations. A compiled-in plugin's own table (`host.table`) is made when the
database opens and never migrated: a change to its shape is the plugin's own to make
([Plugins](../plugins.md)). Everything else a plugin keeps is records, which need none.

**Readers are tolerant.** Code reading rows, documents and stored JSON ignores what it does
not know and fills in what is missing with its default, so a release runs on a database the
next one added to.

**Before 1.0, a break is written down in the commit that makes it.** Removing, renaming or
changing the behaviour of anything plugins, apps or scripts build on adds an entry to
`BREAKING.md` under `## Unreleased`: a `###` heading with the item in backticks, as
`plugin surface` names it (`call:money.texts`, `event:role.created`), then what changed and
what to do instead, with a before and after. The Release workflow fails when an operation,
host function, event or mod is gone with no entry, names the section after the release, and
puts it in the release notes.

**Every template feature is in one list** (`src/template/features.zig`): `Publr.build.*` and
`Publr.request.*` functions are listed there, and the compiler refuses one the list lacks; the
page's words, directives and a component tag's attributes are read from where they are handled
(`expression.zig`, `markup.zig`, `json_script.zig`, `components.zig`); `app.zon` and
`addresses.zon` settings from their structs. A new function goes in the list; a new directive or
attribute goes in its file's list, which both the matching and the features read.

**From 1.0, removing something takes a deprecation first.** An operation declares
`pub const deprecated: publr.Deprecated = .{ .since = "1.2.0", .removed_on = "2028-03-01",
.instead = "...", .migration = "..." }`: it keeps working until `removed_on`, at least 24
months after the release that deprecates it, and the day moves later, never earlier;
`--help`, the CLI and REST say so; only a major removes it. The Release workflow refuses
anything else (`scripts/surface.zig`). `zig build deprecations` lists them by day.

**From 1.0, a change keeps the name.** Every caller has an API date: a plugin's and an
app's `.api` (written once, when it is made), an outside caller's `Publr-Api` header or
`--api`. An operation that changes keeps its name; the code as it was moves into
`<namespace>.legacy_<YYYY_MM_DD>_<verb>`, deprecated, and a caller dated before the change
is routed to it (`src/sdk/api_date.zig`). A host function keeps its one name and its native
asks `api_date.before(ctx.api, day)`. A new tag of an enum plugins are handed is a change
too: the release check names it (`tag:` items of the surface).

**From 1.0, what older plugins see of something new is decided once.** A release adding
something plugins and apps written before it never knew says what they see of it in
`OLDER_CALLERS.md`, under `## Unreleased`; the release names the section and puts it in
the notes, and every later release keeps it.

**The Release button checks the kind.** A patch with a migration, or a minor whose
migration is one-way, is refused; a schema change with no migration is refused; a minor
without a migration is allowed and flagged.

## Upgrade tests

Upgrade tests start at the release `fixtures/upgrade/START` names: 0.7.5, whose
`schema.sql` is the baseline of core's migrations (`baseline` in
`src/lib/db/migrations.zig`). From it on, every release attaches its upgrade site to its
GitHub release (`upgrade-<version>.tar.gz`): a site its own binary seeded through the CLI,
every table filled, with `facts.json` saying what it made. It also attaches
`upgrade-lived.tar.gz`, one site every release has opened and seeded on. The sites are release
assets, never files in the repository; CI fetches them into `.zig-cache/upgrade-sites/`.
`zig build upgrade` (part of `verify-full` and CI) updates every one with the current build
and checks the shape, every fact, the site served, a write, and that the gate's backup puts
it back. No release is asked to run on a later one's database: an update that fails puts the
backup back with the binary.
Released migrations are compared with their tags and may never change. The Release workflow
makes the new site with the release binary; its notes are the changelog.

**Every release replays the answers of the ones before.** `zig build replay -- record
<publr> <out>` runs the two-mode steps on a fresh site on a fixed day with the fixture
plugins installed (the sampler uses every part of the plugin contract) and keeps the steps,
the answers (ids and times masked) and the plugins' modules as built. The Release workflow
attaches it (`replay-<version>.tar.gz`) and replays every earlier release's recording with
its own modules (`zig build replay -- check <publr> <recording>...`). From 1.0 a different
answer within one major fails the release; before, and across a major, it is shown.

**A release is Latest as soon as it is published.** Publr releases stand on their own: Cloud
runs them when its own release moves to them. Tools that must not get ahead of Cloud (the
`publr` command and Desktop, for new sites and for updating sites on a computer) follow the
release Cloud runs, which they ask Cloud for.

**The workflow names the release's migration.** It renames `unreleased.zig` to
`<version>.zig` and gives its entry in `src/lib/db/migrations.zig` the version as its name,
so a released binary never records a migration as `unreleased`. It fails when an entry is
still named `unreleased` and there is no `unreleased.zig`.
