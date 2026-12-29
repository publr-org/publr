# `activity` and `errors`

Two logs of what happened, kept forever and never changed: `activity` has one entry per
completed write, `errors` one per call refused or failed, reads included. Administrators
read them; nothing writes them but the calls themselves. Inputs are stored with secrets
replaced by `•`.

| Command | What |
|---|---|
| `activity list [--actor <a>] [--operation <op>] [--unit <u>] [--since <ms>] [--until <ms>] [--before <id>] [--limit <n>]` | What was done, newest first |
| `errors list [--actor <a>] [--operation <op>] [--since <ms>] [--until <ms>] [--before <id>] [--limit <n>]` | What was refused or failed, newest first |

An entry names its top-level operation, who called it (a user id, `system`, `anonymous`,
`plugin:<name>`), the app, the input, and for activity what it changed (`record:<id>`,
`plugin:<name>`, `content_type:<handle>`) and the operations it set off inside. An error
entry has the error's name, its message, and the inner operation it came from.
A call that ran out of memory is there too, error `OutOfMemory`: its entry is written in
room of its own, its input kept when short and named by its size when not (a record call's
never, as it may hold what a vault seals), and the command says `out of memory`.

```
$ publr --as-admin plugin disable --names cart,inventory
$ publr --as-admin activity list --operation plugin.disable --limit 1
{ "entries": [ { "id": 41, "operation": "plugin.disable",
  "input": { "names": [ "cart", "inventory" ] },
  "units": [ "plugin:cart", "plugin:inventory" ], "calls": [], … } ] }
$ publr --as-admin plugin enable --names cart,inventory
```

Page back with `--before` set to the page's `next_before` (0 after the oldest). A page holds at
most 2 MiB of inputs, so a page of bulk calls (`create_many`, `seed`) has fewer entries than
asked; the next page goes on from it.
