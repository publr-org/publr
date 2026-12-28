# CLI: `merge`

A branch merges into the copy it was made from (the live site, or another branch), three ways
against its base: what it changed since it was made is applied over what is there now, so
changes made there meanwhile stay, and a part both changed differently is a conflict, never
overwritten. Every operation is for administrators. The browser build keeps no branches:
there every call answers `NoBranches` ("Branches are unavailable here"). Back to the
[CLI reference](../cli.md).

## `review --branch <slug> [--into <copy>] [--after <unit>]`

Runs in the copy merged into: the branch's base, unless `--into` names another (the copy
answering; from elsewhere, `publr --env <it>`), else `Elsewhere`. Lists every unit the branch
changed since it was made, content and structure: records and terms (grouped by their type),
content types and taxonomies with their fields, custom field groups, apps (with how many
files changed), installed plugins, and a native plugin's source. Each says whether it was
added, changed or removed, and the parts changed here too, differently: its conflicts. Where
the last merge on one side left it exactly as the other has it now (the same branch merged in
both), only that side changed it since: no conflict. A merge rolled back or reverted no longer
counts, nor one where a part was set back by hand: those are conflicts again. The project's
tests are one change (`file:tests`). 200 changes a page, by unit (`next` is the next page's
`--after`), each page with `totals`.

## `accept --branch <slug> [--exclude <units>] [--resolve <choices>]`

Merges every change but those excluded, by unit or by group (a type's handle, `Apps`), as one
change through `merge.write`. Excluded means "not this time": the branch keeps everything,
and can be merged again. A conflict is settled before it merges, or its change is excluded:
accepting refuses an unsettled one (`Unsettled`), and one changed here since on a part the
merge changes too (`Conflict`). It answers `applied`, or `held` when a plugin keeping the
site's history holds it for later.

## `inspect --branch <slug> --unit <unit>` and `settle --branch <slug> --unit <unit> --choices <json>`

`inspect` reads one change part by part: each field in the type's order, each side's values,
who changed it, and the choices kept for it. `settle` keeps a choice for every part both sides
changed: `ours` (as here), `theirs` (as in the branch) or `values`, a JSON array of the
person's own. Choices are kept in this copy against the two states they were made on: the
review drops any whose change moved on either side since, and accepting checks them again.

## `pull`

Runs in a folder that is a copy of a site elsewhere, after `publr pull` put the site as it is
now in `.publr/pulled/` because the copy holds work not yet pushed. Merges it into the copy
three ways against the copy's base (`.publr/base/`, the site as the copy last took it), so
the copy's work stays: every change that merges cleanly is written as one change. A change
both made differently waits on the copy's own review, the branch `pulled`
(`/admin/merge/pulled`), settled and merged there as any branch's (`merge review`, `settle`
and `accept` take `--branch pulled` too). Once all of it is in, the copy's base becomes what
was pulled and `.publr/pulled/` goes. It answers `taken`, `settling` (with how many conflicts
wait and where) or `held`.

## `mark --branch <slug> --status <status> [--body <text>]` and `status --branch <slug> [--wait <seconds>]`

Run in the branch itself. `mark` keeps what a reviewer said: `approved`, `needs_changes`,
`commented` (which needs a body) or `withdrawn` (the verdict standing taken back), with the
branch's newest write. `status` answers the verdict standing, whether the branch is still as
it was then (`current`), its newest write (`newest`), and every review said. With `--wait`
(1 to 3600 seconds) it answers once another review is said, asking again every 3 seconds in
its own process, or after the time given ("nothing new"). The `publr` command asks the branch
`--branch` names by itself; in a folder that is a copy of a site elsewhere, that is the branch
it pushed, on that site, with no `--branch` needed.

## The admin

People see a branch as a session. Build's Your sessions, and Build › **Sessions**
(`/admin/build/sessions`), which lists every session Build lists (each open
for review, each merged since, and the person's conversations), offer each open one
**Preview** (its site, signed in), **Review** (`/admin/merge/<branch>/approve`, in the
branch: what it changed, its pages beside the live ones, its conversation, the verdict),
**Merge** and **Discard** (`/admin/merge/<branch>/publish`, with `?discard=1`, asked once
more in the copy it merges into). A session nobody touched for a week says "Untouched for
a week"; it is never removed by itself. The whole merge, every change in a table, is at
`/admin/merge/<branch>` in the copy merged into, with the resolver at
`/admin/merge/<branch>/resolve` and one change at `/admin/merge/<branch>/change`. Merged
whole, a branch is closed when asked; discarded, it is deleted.

## For plugins

The units a merge reads and writes are core's calls for any plugin moving a site's data
between copies: `merge.changes` (what one copy changed since another, three ways),
`merge.inspect_unit` and `merge.compare` (one unit part by part), `merge.resolve_unit` (a
conflict settled), `merge.capture` (units as they are now, or as last committed),
`merge.affected` (the built pages a change rebuilds) and `merge.write` (units written as one
change). `merge.write` records nothing: a plugin keeping the site's history hooks it, `after`
to record what each unit was and became, and `before` to hold it (setting `held`: nothing is
written, and the accept answers `held`). Unit states are kept once by hash (`merge_states`),
files by the hash of their bytes in `data/merge/files/`. An installed plugin's unit is its row
without its manifests, which follow from the modules its hashes name: a merge compares and
shows its version, module and settings, and writing a module this copy never had takes the
manifest from that module.
