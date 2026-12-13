# CLI: `update`

Updating this site's Publr to a newer release, and stepping back. Administrators only, on a
running server: the commands reach it through the CLI next to it. What an update does, step
by step, is in [Updates](../updates.md). Where Publr Cloud runs the site, it keeps Publr up
to date, and `apply` and `rollback` answer `Managed`.
Back to the [CLI reference](../cli.md).

## `update status`

The release running, what the last update did, the release kept to go back to, and the
backups taken before updates.

Output: `{ "version", "managed", "step", "target", "message", "previous", "check", "prepared",
"backups" }`. `check` is what the release found on a copy of the site when that stopped the
update (`problems`, `plugins`, `prompt`); `prepared` the work a computer sent for a newer
release, waiting for the update. `step` is `idle`, the step an update is on (`downloading`,
`verifying`, `rehearsing`, `swapping`, `restarting`), then `done` or `failed`.

```
$ publr --as-admin update status
{
  "version": "0.4.0",
  "managed": false,
  "step": "done",
  "target": "0.4.0",
  "message": "Updated to 0.4.0 (from 0.3.2)",
  "previous": "0.3.2",
  "backups": [{ "name": "2026-11-02T100000-0.3.2-to-0.4.0", "from": "0.3.2", "to": "0.4.0", "at_ms": 1793613600000 }]
}
```

## `update check`

The releases newer than this one, newest first, each with its kind against this release
(`patch`, `minor`, `major`) and its notes. Fails `Unreachable` when GitHub cannot be reached.

## `update apply`

| Field | Type | Default |
|---|---|---|
| `--version` | text | required |
| `--anyway` | true, false | false |

Starts the update and answers at once (`{ "started", "kind" }`); `update status` follows it.
The release is downloaded, checked against the checksums Publr signed, and checks a copy
of the site: the database, every plugin, every page. What works today and would stop ends the
update with nothing changed, listed under `check` in `update status`; `--anyway true` moves with
it, unless the database itself is refused. Then the release is swapped in and the server
restarts as it, the plugins that need another version with it. If it cannot open the site, the
release before comes back by itself.

## `update rollback`

Goes back to the release this one replaced (`{ "started", "to" }`): the kept binary is
swapped back and the server restarts. The data stays, unless this release's migration was
one-way (a major's): then the backup taken before the update is put back.

## Not operations

These open the database without the gate, so they work on one it refuses:

| Command | What it does |
|---|---|
| `publr db check` | What this release would find opening the database; exit 1 when it would refuse it |
| `publr db verify` | Whether the database file is whole (every page, index and reference read); exit 1 when it is damaged. Run it on a copy before counting the copy as a backup |
| `publr db conform [--dry-run]` | Bring a database this release refuses only for its shape to this release's shape, after a backup; exit 2 when it is not one to conform. See [Updates](../updates.md) |
| `publr db tables` | Every table, its rows, and whether it is core's |
| `publr db draft <schema.sql>` | The next migration, drafted from what this build's schema adds to that one |
| `publr site fits [--json]` | Whether this Publr has everything the site uses: its templates, the operations its pages and scripts ask for, its plugins. Only reads, at once; exit 1 when something is missing. See [Updates](../updates.md#does-that-release-have-everything-the-site-uses) |
| `publr site compare <before> <after> [--pages <n>] [--report] [--json]` | Two running sites with the same content, page by page in a browser: what is gone, new or looks different; exit 1 when a page is broken after. See [Updates](../updates.md#how-will-its-pages-look) |
| `publr site check [--against <publr>] [--with <folder>] [--prepare] [--pages] [--report] [--json]` | Whether the site can move to this Publr: a copy opened, every plugin started, every page built; exit 1 when something that works would stop. See [Updates](../updates.md#will-this-site-run-on-a-newer-publr) |
| `publr site step-back [--to <release>]` | A stopped site left as an earlier release needs it: plugins built for a later Publr on the version they ran before, and the apps an update brought replaced by those before it. The updater and Publr Cloud run it as they go back |
| `publr backups` | The backups taken before each update, newest first |
| `publr restore <name>` | Put the site back as a backup holds it; stop `serve` first |
