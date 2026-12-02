# CLI: `access`

Who a record or a file is open to beyond its type's default. A type's default says who
reads its live records: Public is anyone; otherwise the `access` list in its definition
(`signed_in`, `role:<name>`, `person:<user id>`, `field:<name>`, a plugin's key or rule),
and no one else but staff. A record or a file may have rows of its own instead: who
(`anyone`, `signed_in`, a role, a person, a key or a rule) and a
status. A record with rows is open by those alone; with none, by its type's default. Only
a live status opens anything: core's are `scheduled`, `active` (live), `suspended`,
`expired` and `revoked`, and plugins add their own. Reads never look at a clock: a drip is
a `scheduled` row and a job queued to make it `active`. Staff whose roles reach a type read
its records whatever access says. Back to the [CLI reference](../cli.md).

Editors and administrators call these; a plugin, for the types its `access.write` names.

## `give --record <id> --who <who> [--status <status>]`

Opens the record to `who` with `status` (`active` unless said); a row for the same record
and who has its status set instead. Output: `{ "access": { "id", "record", "who",
"status", "live", "created_at", "updated_at" } }`.

```
$ publr access give --record a1b2c3d4e5f60718293a4b5c --who role:courses.yoga --status scheduled
```

## `transition --id <row> --to <status>`

Moves a row along a transition core or a plugin declares: `scheduled` to `active`, `active`
to `suspended` and back, `active` to `expired`, any to `revoked`. `NotAMove` when no
transition leads there.

## `remove --id <row>`

Deletes one row. A record left with none follows its type's default again; to keep someone
out, move their row to `revoked` instead.

## `reset --record <id>`

Deletes every row of the record: its type's default decides again.

## `list --record <id>`

Its rows, oldest first; `same_as_type` when it has none, and `type_default`, who the type's
default opens it to.

## `statuses`

Every status rows take, with whether it opens anything (`live`), and every transition.

## `rule_changed --rule <plugin>.<rule>`

A static rule's kept answers go: it is asked again on the next read, and every page and
static island that read a record it opens is drawn again. A plugin calls it for its own
rules without asking; staff with `access.*` for any. Output: `{ "forgotten" }`, how many
kept answers went.
