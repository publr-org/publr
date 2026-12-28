# CLI: `branch`

The site's copies: production (the site's own folder) and its branches, each a folder under
`data/branches/` with its own database and server, reached at `<site>/branches/<name>/`.
A copy has the site's apps, plugins, tests and `publr.zon`. Every operation is for administrators; `--env <name>` runs any other command inside a copy.
The browser build keeps none: there every call answers `NoBranches` ("Branches are
unavailable here"). Back to the [CLI reference](../cli.md).

## `list`

Production first, then the environments (where a plugin offers them) and the branches, each
with its address under the site's, whether its server runs, what it was made from and when,
and for a branch its `review`: its merge review on the live admin
(`<admin>/admin/merge/<name>/approve`), where a person signed in to the site is taken into
the branch, signed in, to merge it or not (a plugin may name another). Plugins add `aliases`.

## `create --name <name> [--from <copy>]`

A branch of `from` (production by default; any copy, so branches nest). Its slug is made
from its name; a slug taken is refused (`Taken`), and so is a copy the drive has no room for
(`NoRoom`). A folder that is itself a copy of another site (`.publr/clone.json`) makes no
branches (`InACopy`): its work goes up as one branch with `publr push`. Answers the new
branch, with its `address` (its preview) and its `review`.

## `update --name <slug> --title <name>`

A new display name; the slug, and so its folder and address, stays.

## `open --name <slug>` and `stop --name <slug>`

Start a copy's server, or ask it to stop. A copy at rest also starts by itself when its
address is asked for, and stops again after 15 minutes without a request. Never the live
copy, nor the one answering.

## `switch --name <slug> [--path <page>]`

A one-time address that signs you in to that copy's admin as the same account, on `path`.
For people only (not `--as-admin`).

## `delete --name <slug>`

Stops its server and removes its folder with its database: what it held is gone. Never the
live copy, production, the copy answering, or a copy another was made from.

## `locate [--name <slug>]`

Where a copy is on this machine: its entry, folder, database and, for a branch, its base.
What comparing copies (a merge) reads.

## `room [--from <copy>]`

What a branch, and an environment, of `from` (production by default) would lack on the drive:
`needed_mb` and `free_mb` for each, both 0 where it fits. For a page offering to make a copy
to say so beforehand; `create` refuses such a copy anyway.

## The admin

A person never makes, renames or deletes a branch in the admin: there a branch is a
session, born from an agent's work (`create`, or `publr push` from a copy) and gone when it
is merged or discarded. Build's Your sessions lists the open ones, each with Preview,
Review, Merge and Discard; inside one, a slim bar over its admin and its pages says whose
session it is and that it is not live, with its review and the way back to the live site.

## For plugins

Four mods change what branches show: `branch.live` (the name of the copy the site's own
address serves; production by default), `branch.kinds` (`{ environment }`: whether
lasting environments may be made too), `branch.entries` (each copy as listed: other names
for it, where it is reviewed) and `branch.bar` (the slim bar inside a copy: shown or not,
its words, its review and the way back; core shows it in a branch that is not live).

What core's admin leaves out a plugin adds: a switcher between the copies in the top bar
(an `app_picker_segment`), a page making, renaming, starting and deleting copies by hand (a
plugin page over these operations, with `room` to warn first), and on each of its rows the
row actions on the slot `branches` (`publr.operations.branch.slot`).
