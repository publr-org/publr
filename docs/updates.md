# Updates

A site made by Publr 0.7.5 or any later release updates to any later one, skipping as many
releases as it likes. Sites made by 0.7.3 and 0.7.4 have 0.7.5's database and update the
same way. Every update backs the whole site up first. This page says what an
update does and how to run one; what a change to Publr must do to keep that true is in
[Changing Publr safely for updates](contributing/updates.md).

## What the version says

| Kind | Example | What it does to a site |
|---|---|---|
| Patch | 0.8.2 → 0.8.3 | Nothing to the data: the database's shape is 0.8.0's. Updating swaps the binary. |
| Minor | 0.8.x → 0.9.0 | Runs one migration. It adds tables, columns and indexes, and may replace what Publr works out from the content, such as the search index. What people made stays as it is. |
| Major | 0.x → 1.0 | Something plugins, apps or scripts rely on was removed after six months deprecated, or the database changed in a way that changes what people made (a drop, a rename, data rewritten). |

## Opening a site

Every command and `serve` open the database through one gate before anything reads it:

- **A new database** is made from `schema.sql`, and every migration the release knows is
  recorded as done.
- **The same release as last time**, nothing to make: the shape is compared with what this
  release expects, and it goes on.
- **Another release opened it last**, or a migration is due, or a table is missing: the
  whole site is backed up, then, in one transaction, the migrations run, missing tables
  are made, and the shape, the references, the file's integrity and a write of each kind
  (a user per role, a record per type, a term per taxonomy, all rolled back) are checked.
  Any failure rolls it all back and refuses to start, saying why. Otherwise the release is
  recorded and `publr.updated` goes into the activity log.
- **A newer release migrated it**: this one runs on it if that was one minor's migration
  that only added. Otherwise it refuses, naming the release and the backup to put back.

`publr db check` says what the gate would find without opening it: the release that last
opened the database, the migrations to run, and every way the shape differs, each one
`fine` or `refused`. It runs the migrations on a copy in memory first, as the gate would, so
a database with migrations to run is one it opens. `publr db tables` counts every table's
rows.

## A database a development build made

A development build of Publr may make a database whose shape its release does not have: the
migration changed before the release. The release refuses it. `publr db conform` brings it
to the release's shape:

1. It backs the whole site up first, as every update does, and names the backup.
2. It runs what the gate runs: the migrations, the missing tables.
3. It rebuilds each table whose shape the release refuses, and drops the unique indexes and
   triggers the release does not have.
4. A row the release's rules refuse, and a value of a column the release does not have, are
   left out: written to `left-out.json` in that backup, never dropped unseen. A column the
   release holds without NOT NULL and default, where the database held its default for
   "none", gets NULL in its place.
5. It forgets migrations no release knows (`unreleased`) and records the release's own.

All of it is one transaction; it lands only when `publr db check` would then open the
database. `--dry-run` changes nothing and lists the same lines: `rebuild <table>`,
`drop index <name>`, `null <table>.<column>`, `leave-out <table> <n> rows`,
`leave-out <table>.<column> <n> values`, then `conform: <n> change(s), <m> left out`, or
`conform: nothing to do`. It refuses a damaged database, a newer release's, and one without
a settings table, with exit 2.

## Backups

Before every update the whole site is copied to `<data>/backups/<time>-<from>-to-<to>/`:
the database (a consistent copy, while others read), the media library (hard-linked, which
costs no space, since a media file is never rewritten in place), installed plugins,
`apps/`, `plugins/` and `publr.zon`. The last three are kept. `publr backups` lists them;
`publr restore <name>` puts one back once `serve` is stopped, after keeping the site as it
is in a backup of its own.

## Updating a self-hosted Publr

Settings › Updates shows the release running and checks for newer ones, each with its
kind and what it means. Update starts it; the page follows it to the restart:

1. **Downloading** the release for this machine from GitHub.
2. **Verifying**: `SHA256SUMS` must carry Publr's signature (Ed25519; the public key is in
   the binary) and list the binary's SHA-256. A checksum from the same page alone proves
   nothing.
3. **Checking**: the new release [checks a copy of the site](#will-this-site-run-on-a-newer-publr):
   its database, every plugin, every page. Anything that works today and would stop ends the
   update; the site never changed, and the page lists what to fix, with a prompt for an agent.
   *Update anyway* moves with it all the same, except when the database itself is refused.
4. **Swapping**: the binary goes in place of this one, which is kept beside it as
   `publr.previous`.
5. **Restarting**: `serve` stops, lets go of everything, and becomes the new binary with the
   same arguments. Its gate backs the site up and migrates it, and the plugins that need
   another version take the one the check found.

If the new release cannot open the site, it puts back the one it replaced and the site as it
was, from the backup it took, and runs that instead; the page says it failed and why. Nobody had
used the new release by then, so nothing is lost.

Once the new release serves the site, there is no going back to the one before: the check finds
what would break before anything changes, and a fault found later is fixed in the site or in the
next release. For an emergency the backup is there ([Backups](#backups)): stop `serve`, run
`publr restore <name>` and start the release that made it. Everything saved since the update is
then gone from the site, and kept in the backup `restore` takes first.

The same steps run from the CLI:
`publr --as-admin update check`, `update apply --version 0.4.0`, `update status`
([`update`](cli/update.md)). `serve --auto-update patch` looks once a day for a newer patch
of the running minor and applies it the same way; minor and major releases are a person's
decision.

The binary must be writable by the user `serve` runs as. `PUBLR_RELEASES_URL` and
`PUBLR_RELEASES_API` point the downloads and the release list at a mirror; the signature is
checked wherever they come from.

## Will this site run on a newer Publr?

`publr site check`, run by the release the site would move to, answers it and changes
nothing. First it reads what the site uses of Publr and compares it with what the release has
(`publr site fits`, below), at once: a site it lacks something for goes no further. Then it
copies the site, opens the copy (the database migrated), starts every enabled plugin, builds
every page and island of every app, and draws the pages made per visitor once.

```sh
./publr-0.11.0 --db data/publr.db site check --against /usr/local/bin/publr
```

- **Plugins** that do not run on that release take the newest version the marketplace has that
  does, when the installed one is the marketplace's too; `plugin` lines name them, and what a
  new version asks that only an administrator may grant waits on its page. A plugin the site
  builds itself has to be built again: `publr upgrade` does it on a computer that has its
  source.
- **`--against <publr>`**, the release the site runs now, looks at the copy first: what is
  broken there already is listed apart and stops nothing. A release from before 0.11 has no
  check of its own: it serves a copy of the site, and each page and island this one cannot draw
  is asked of it; one it cannot answer either is broken already. Apps under a subdomain are not
  asked.
- **`--with <folder>`** tries work prepared for that release: its `apps/` in place of the
  site's, its `plugins/<name>.wasm` in place of those installed.
- **`--prepare`** keeps the plugin versions it found in `<data>/updates/plugins/<release>/`,
  which that release takes in as it first starts.
- **`--json`** prints `{ publr, ok, problems: [{ kind, where, file, why, visit }], already,
  plugins, prompt }`. It exits 0 when the site can move, 1 when something stops it.

The copy opens in a process of its own, stopped after ten minutes: a release that hangs or
crashes on a site is an answer too. Nothing in the copy reaches anyone: no email, no webhook,
no queued work runs there. The updater, Publr Cloud, `publr upgrade` and Publr Desktop all ask
this one check.

### How will its pages look?

```sh
./publr-0.11.0 --db data/publr.db site check --against /usr/local/bin/publr --report
```

When nothing above stops the site, both releases serve a copy of it on this computer and a
browser goes through every page its links lead to, on both. The copies hold the same content, so
what differs is the release's doing. There is nothing to write.

- **Broken**, which stops the move: a page that does not open, answers an error, leads elsewhere
  or has a new script error.
- **Changed**, which a person judges: what is gone, new, reads or looks different, named and
  marked in both pictures. A thing that only moved is said to have moved.
- What changes by itself (a clock, a random order) is left out: the release the site runs is
  looked at twice, and what differs between those two does not count.

`--pages` does the same without opening the report, and needs `--against`. At most 40 pages are
looked at, three of many alike (`/products/…`), as a visitor who is not signed in, in a window
1280 wide; the number left out is said. The pictures are kept in `<data>/updates/compared/`.

**The copies reach no one.** Before they are served, everything waiting in them is dropped
(emails, webhooks, queued and scheduled work), with their keys to other services and who they
trust to sign people in; then they run as copies, offline.

`publr site compare <address before> <address after>` does the same for any two running sites
with the same content: before and after a change, a site and its branch.

### Does that release have everything the site uses?

```sh
./publr-0.11.0 --db data/publr.db site fits
```

Nothing is copied, started or changed, so it is safe on the live site. It reads the files in
`apps/` and the installed plugins, and names each with its line:

- **missing**: something a template calls (`Publr.build.…`, `Publr.request.…`, `set:…`), a
  setting in `app.zon`, or an operation a page or a script asks for, that this release does not
  have. The site would break there, so it exits 1.
- **leaving**: something this release still has and a later one will not, with the day it goes
  and what to write instead.
- **plugin**: an installed plugin that does not run on this release as it is. `site check` looks
  for a version that does.
- **broken now**: an operation a plugin here does not have. No release changes that.
- **not read**: an operation whose name is put together while the page runs
  (`` `/_actions/app.${plugin}.${verb}` ``). Write the name out to have it checked.

`--json` prints `{ publr, ok, lacking, leaving, plugins, broken, unread }`.

## Holding a site

`publr hold --for <seconds>` is for a host that moves a site to another release on a copy of
its data: for a moment nothing is written to the site, its pages go on, and what is copied
meanwhile is the latest there is. It holds the site and the copies it keeps (`environments/`,
`branches/`), for as long as it runs:

1. Queued work under way ends first, none begins, and people go on saving. A job that waits
   for another server is waited for to its end: cut off in between, its work would be done
   again where the site moves. Then requests under way end, and the databases' write locks are
   taken. It says `held` on its output. Queued work that has not ended within
   `--wait <seconds>` (10 unless said): `not held`, and nothing is; a longer wait costs people
   nothing.
2. While it is held, pages, islands, the admin and calls that only read answer as ever, without
   what they note on the side: when a session was last used, a page built on its first visit.
   A request that would write is answered `503` with `Publr-Held: 1` and `Retry-After: 1`;
   nothing of it happened, so the same one can be sent again. Queued work stays in the queue
   as it is, and a command waits.
3. A line on its input, `still`, is answered `held <milliseconds left>`. `let go` ends the
   hold, answered `unbroken`: not one write landed since `held`. It ends too when its input
   does, when its process is stopped or killed, and when its time is over: 600 seconds at
   most, counted by the time of day too, so a machine woken from sleep is not still held. It
   says `over` then: people may have saved since, and a copy taken before is not the latest.

Copy the database with the file beside it (`publr.db` and `publr.db-wal`), and the media and
plugins folders. Nothing is left held when the process is gone: the folder `publr.db.hold`
beside the database holds four empty files that are only ever locked.

## Preparing an update on a computer

Nobody needs a computer to update a site. With one, a copy of the site (`publr clone`) can move
first: `publr upgrade` checks it, builds its own plugins again and moves it; whatever has to
change is changed there. `publr push` from a copy that is ahead of its site then sends its
apps and its own plugins as work prepared for that release
(`POST /api/updates/prepared`). The site stays as it is until its administrator presses Update
in Settings › Updates: the release checks a copy of the live site with that work in it, and
Publr, the apps and the plugins switch together, or nothing does. Content goes up as a branch, as ever, once both run the same release. If the site's apps
changed after the work was sent, the update says so and waits: `publr pull`, then push again.

## On Publr Cloud

`PUBLR_UPDATES=managed`: Publr Cloud keeps the site's Publr up to date, and Settings ›
Updates says so instead of offering updates. Cloud has each new release check a copy of the
project while it runs, and moves it only when nothing would break, its plugins with it; the
others stay on their release, fully working, and the dashboard says what has to change. Work
sent with `publr push` is tried the same way, and the project moves when it passes.
