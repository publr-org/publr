# Breaking changes before 1.0

Before 1.0, any release may change what plugins and apps build on, without notice. Each
release lists here what it broke and what to do instead, newest first. Upgrading a project:
read the sections after its release, or run `publr upgrade --prompt`, which keeps only what
the project uses.

Each entry is a `###` heading holding the item in backticks, named as `publr plugin surface`
names it (`call:money.texts`, `event:role.created` for an event a plugin emits or hooks,
`mod:media.base`, `host:publr_call_shaped`, `template:…`, `sdk:…`, `cli:…`, `config:…`),
then what changed and what to do, with a before and after where it helps. A change of
behaviour under the same name is an entry too. New entries go under `## Unreleased`; a
release renames it to its version and day.

## Unreleased

## 0.12.0 (2026-12-29)

### `call:media.file`, `call:media.view`, `call:access.give`, `call:trash.list`, `call:health.large_images`: a type kept to roles

A Private type that names staff roles (`.roles`, or its settings) keeps its files to them and to
administrators everywhere: other staff get "not found" at `/media/<key>`, from `media file` and
`media view`, and cannot give access to its records. Before, those ways let in
whoever read the media library. The sender of a file, and whoever `access give` names on it, still
open it. The trash, the Media page's counts and Health's large images leave such files out for other
staff too. Nothing to do, unless staff relied on it: give them one of the type's roles.
### `call:media.read`

`GET /media/<key>?w=` and `media.read` with a width or height resize every image type, not only
JPEG and PNG. Before, a WebP, GIF, AVIF, BMP or ICO came whole; now it comes smaller, as WebP
(a moving one still moves), or as PNG or JPEG for a browser without WebP. `media.read` with no
`format` answers WebP for them: read `mime_type`, or ask for a `format`. An SVG comes as it is,
as before.

### `call:plugin.add`, `call:plugin.upload`: over a plugin never enabled

Another module for a plugin that was added and never enabled takes its place as new, and answers
`update` false: start it with `plugin enable`. Before, it waited as the plugin's next version
(`update` true) for `plugin update`, which left the plugin disabled. A plugin enabled once is as
before, disabled or not. A script that reads `update` needs nothing; one that always runs `plugin
update` after adding reads `update` first.

### `cli:site export`

The project's `tests/` folder goes with the site: `site export`, a pack, a push, a pull, a clone
and a move to Cloud carry it, and so do a branch and its merge (`node_modules` stays behind).
Before, it stayed in the folder it was written in. The `publr` command leaves the tests in the
folder, and says so, when it pushes or deploys to a site whose Publr is before this one. That
Publr refuses a packed file or an export that holds tests ("it was made by a newer Publr"):
update it first, or export with `--no-tests`.

Before: `site/` held `publr.zon`, `apps/`, `plugins/`

After: `site/` holds `publr.zon`, `apps/`, `plugins/`, `tests/`

### `template:public fonts`

A page names a font of the app's `public/` by an address that holds the file's hash, so
browsers keep it a year. The plain address still answers. A test or a script that looks for
the plain address in a page's HTML looks for the new one; a tool that copies a page's fonts
takes them from the addresses in the page. After replacing a font on a running server, run
`publr apps load`.

```html
<!-- before -->
<link rel="preload" as="font" href="/fonts/inter.woff2" crossorigin>
<!-- now, printed from the same template -->
<link rel="preload" as="font" href="/_app/public/5f1c0a9be27d4486/fonts/inter.woff2" crossorigin>
```

### `template:set:html`, `template:set:markdown`

A link in printed markup no longer gets `rel="nofollow noopener"`: the author's `rel` and
`target` are written as they are, as `id`, `role`, `aria-*`, `<picture>` and `<source>` now
are. `<video>` and `<audio>` reach the page too. Where links must carry `nofollow` (text
visitors write), write it in the HTML.

```html
<!-- before: <a href="https://example.com"> printed as -->
<a href="https://example.com" rel="nofollow noopener">
<!-- now, printed as written -->
<a href="https://example.com">
```

### `cli:plugin install --version`

For a plugin that is installed, asking for another version fails with
`OtherVersionInstalled`. Before, it answered as done and the version stayed as it was. Leave
`--version` out to enable the plugin, or to get its missing module back.

### `cli:merge accept`

Merging a branch that changes a plugin whose module is missing fails with `ModuleMissing`,
naming the plugin, and nothing is written. Before, it failed with `Unavailable`. `merge
review` lists each one in `warnings`: build or install the plugin in the branch, or leave it
out with `exclude`.

### `call:record.save`, `call:term.save`, `call:settings.save`

A group given in part keeps its other fields and their translations, at every depth, as a
field left out at the top always did. Before, the group became only what was given. To empty a
field of a group, give it as null; to empty the group, give the group as null. Lists are still
given whole. A plugin saving its own record through `Records.save` still writes a group as
its struct, whole.

```sh
# the rest of hero stays now; before, hero held only portrait
publr record save --id <id> --document '{"hero":{"portrait":"<media id>"}}'
# hero with nothing but portrait
publr record save --id <id> --document '{"hero":{"portrait":"<media id>","title":null}}'
```

### `call:content_type.update`, `call:taxonomy.update`

On a type or taxonomy a plugin declares, a change to anything the plugin declared (a field's
`dimensions`, its rules, the type's name) is refused, naming it. Before, the update answered as
done and left it out. Send what `content_type get` gave with only your own fields, field group
and taxonomies changed.

### `sdk:record.define`, `sdk:content_type.Def`

A content type no longer has a `url` ("Accessible via URL" in the admin). It built nothing:
which records have a page is decided by the apps' templates alone, a `[slug]` route's
`Publr.build.getEntry({ type, where })`. The admin's editor takes the address it shows from
them, and a slug field is no longer required by the type. Take `.url` out of
`publr.record.define`: a plugin that has it does not build (``no option `url` ``). An installed
module built before keeps running, its `url` ignored. Types on a site need nothing done.

Before: `publr.record.define(Post, .{ .name = "blog.post", .public = true, .url = "blog" })`

After: `publr.record.define(Post, .{ .name = "blog.post", .public = true })`

### `call:content_type.create`, `call:content_type.update`, `call:content_type.validate`

A definition with `url` is refused as any key no definition has: leave it out.
`content_type.get` no longer answers it.

## 0.11.4 (2026-12-28)

## 0.11.3 (2026-12-22)

### `template:Publr.t`, `template:Publr.tx`, `template:Publr.tn`

A `.publr` template writes the texts it translates in the call itself, as plain strings, so
translators are given them. A text read from a variable, or one with `${…}` in it, is refused,
and the app does not load: every page answers 503 until the text is fixed (`publr upgrade
--check` says so before updating). Before, it was drawn, and translators never saw the text.
Values still go in `{ name: value }`. In PTSX the same holds for every `Publr.t`, `tx`, `tn`,
`dt`, `dtx` and `dtn`, wherever the call is.

Before: `const labels = { held: 'Held', paid: 'Paid' };` then `Publr.t(labels[status])`

After: `status === 'held' ? Publr.t('Held') : Publr.t('Paid')`

### `sdk:Publr.reactive`

In PTSX, state made at the top of a module (`export const counter = Publr.reactive({ runs: 0 })`)
is one for the whole page, shared by everything that draws or imports it, as in plain
JavaScript. Before, each time the component was drawn it had a copy of its own. State made
inside a component is still its own each time it is drawn.

A component drawn more than once on a page that kept its state at the top of its module moves
it inside: `Publr.reactive({ … })`, or `Publr.state(value)`, read and written as `.value`. Parts
in other modules take it from the component around them with a context.

Before:

```tsx
export const counter = Publr.reactive({ runs: 0 });
export function Counter() {
  return <button onClick={() => { counter.runs = counter.runs + 1; }}>{counter.runs}</button>;
}
```

After:

```tsx
export function Counter() {
  const runs = Publr.state(0);
  return <button onClick={() => { runs.value = runs.value + 1; }}>{runs.value}</button>;
}
```
### `call:media.sync`

Takes any number of files in one call: it takes in the first hundred (fewer when they are
large) and answers, and queued work takes in the rest, two hundred at a time a second apart. `more` no longer means "run it again":
it means files are still on their way, and the new `queued` says how many; a call meanwhile
takes none itself. Before: `{"added":50,"more":false}` per call, out of memory past ~90
files. After: `{"new":2900,"added":100,"queued":2800,"more":true}` once, the rest in the
library a few seconds later (`media sync --check` shows `queued` going down). A loop that
called it until `more` was false should call it once and wait for `queued` to reach 0.

## 0.11.2 (2026-12-17)

### `call:money.text`

With `money.texts`, `money.main`'s example and a template's `money(price)`: a currency no
plugin describes is written exactly as CLDR (and browsers' `Intl.NumberFormat` with
`style: "currency"`) writes it in the page's language, else the site's main language: its
symbol, separators, grouping, minus sign and where the symbol goes; no longer with the code
run into the amount. Before: `EUR6.50`, `JPY12,000`, `PLN12.00`. After: `€6.50`, `¥12,000`,
`PLN 12.00`, `-$6.50` on an English site; `6,50 €`, `12,00 zł`, `1234,56 zł` and
`12 345,67 zł` on a Polish one (Polish, Spanish, Italian, Hungarian, Portugal's Portuguese and
a few more group only from 5 digits); `12,00 PLN` on a German one; `€ -6,50` on a Dutch one;
`−6,50 €` (a minus sign, not a hyphen) on a Finnish or Swedish one; `₹1,23,456.00` in Indian
English.
A no-break space sits between a code or a word and the amount, and between thousands where a
language groups them with a space (a narrow one in French). A local sign (`zł`, `Kč`) is
written only in its own language, the code elsewhere. Code that compared the text should
compare the amount instead.

### `sdk:money.Entry`

`format` and `decimal` are empty unless set, and an empty `symbol` is the currency's symbol in
the page's language (CLDR's, `publr.currency.symbol(code, language)`): what an entry leaves
empty is written the page language's way. `publr.money.format` takes the language:
`format(&buffer, amount, entry, language)` (`""` for English). An entry that sets `decimal`
keeps its `thousands` (`,` unless set); one that does not takes the language's pair. How
digits are grouped (from how many, in threes or twos) and the minus sign are always the
language's: `EUR 1'234.56` declared whole is `EUR 1234.56` on a Polish page.

Before: `publr.money.format(&buffer, amount, publr.money.written_in(entry, "pl"))`

After: `publr.money.format(&buffer, amount, entry, "pl")`

## 0.11.1 (2026-12-15)

## 0.11.0 (2026-12-14)

### `call:update.rollback`

Gone, with `previous` in what `update.status` answers and the Go back button in Settings ›
Updates. An update is checked on a copy of the site before anything changes, and a release that
cannot open the site still gives way to the one before by itself, with the site as it was. For an
emergency: stop Publr, `publr restore <name>` with the backup taken before the update, and start
the release that made it.

### `call:approval.take_back`

Gone: an approval is decided once. To take a permission back, revoke it from its plugin:
`plugin.revoke` with the plugin's `name` and the permission's `key`, or the plugin's page in the
admin. `approval.get` still lists what an approval granted.

Before: `publr approval take_back --id <id>`

After: `publr plugin revoke --name courier --key http.fetch`, once for each permission

### `call:approval.sessions`
### `call:approval.set_mode`

Gone: an agent's window has no mode a person sets. The rule is the same for every agent: it
grants a plugin the low and medium permissions it picks, and each high one waits for its person
(`approval.list`, `approval.get`), who decides with `approval.approve` or `approval.refuse`.

## 0.10.1 (2026-12-11)

## 0.10.0 (2026-12-11)

### `template:follow`

Gone: a dynamic island no longer says `follow`. Every live island hears what changed over
the page's one connection and is drawn again; `Publr.islands.refresh()` asks on demand.

Before: `<PaymentStatus dynamic follow />`

After: `<PaymentStatus dynamic />`

### `sdk:Host.copies`

Gone: a site's copies are core's branches now (`branch.*` operations, the admin's
Branches page), so a plugin no longer lists them with `host.copies(Operation)`. Read them
with `ctx.call(publr.operations.branch.List, .{})`.

### `call:project.set_clock`

A test site is now one served over plain http at a name for this machine (`localhost`, a
name under it, `127.*`, `[::1]`), besides not hosted and not a copy. A server started at a
plain `http://` name of its own (behind a TLS proxy) counted as one before; there
`set_clock` is now refused with `NotATestSite` and the clock stays the wall clock.

Before: `publr serve --url http://shop.example.com` let `project set_clock` move the clock.

After: serve the test site at `http://localhost:<port>` (or `http://shop.localhost`).

### `sdk:Ctx.enqueue`
### `sdk:Ctx.enqueue_at`
### `sdk:QueueCtx.enqueue`
### `sdk:QueueCtx.enqueue_at`
### `host:publr_enqueue`
### `sdk:ctx.enqueue`

Gone, with `ctx.enqueue_at`: `ctx.queue(Job, in, .{})` queues a run, `.{ .at = time }` for
a moment. Queuing again adds a run; to move one, `ctx.dequeue(Job, in)` takes back the
waiting runs of that job and input, then queue it again. Installed plugins lose the host
call `publr_enqueue`: `ctx.queue` goes through the operation `job.queue`.

Before: `try ctx.enqueue_at(Remind, .{ .note = id }, at);`

After: `try ctx.dequeue(Remind, .{ .note = id });` then
`try ctx.queue(Remind, .{ .note = id }, .{ .at = at });`

A read queues no work: `ctx.queue` inside an operation of kind `.read` (and anything it
calls) fails with `QueuedInRead`, compiled in or installed. A read any visitor could call
let them queue unlimited work. Queue it from a `.write` operation, or answer another
server's data through a job that returns a value, which a page's island calls
(`Publr.request.call`).

### `sdk:job.define_recurring`
### `sdk:publr.job.define_recurring`

Gone: a schedule is cron on the job, `publr.job.define(void, .{ .name, .run, .schedule =
"0 3 * * *" })`, in the site's time zone. The admin's Queued work edits it as cron text;
`job.schedule` takes `schedule` (cron) instead of `every` and `at`.

Before: `publr.job.define_recurring(.{ .name = "tick", .run = tick, .every = .day, .at =
.{ .hour = 3 } })`

After: `publr.job.define(void, .{ .name = "tick", .run = tick, .schedule = "0 3 * * *" })`

### `sdk:publr.job.define`

`.due`, `.ephemeral` and `.timeout_ms` are gone. A job at a record's time is queued by the
plugin's code (in its operation, or a hook on `record.create` and `record.save` about the
type) with `ctx.queue(Job, in, .{ .at = time })`. A `run` that returns a value leaves a
result for whoever queued it, read with `ctx.result(Job, in)` (`.none`, `.waiting`,
`.done`, `.failed`); a page's island still calls it with `Publr.request.call` and waits 30
seconds. Drop `.ephemeral` and `.timeout_ms`.

### `cli:serve`

After a change that reaches built pages (a publish, a setting, a provider, a plugin turned
on or off), `publr serve` drops their files instead of rendering them again; each is built
on its next visit. A script that publishes and then reads `output/<app>/…/index.html`
finds the file missing until the page is opened. Read the page over HTTP, or run
`publr build`, which writes every page.

Before: the page's file rewritten within a second of the publish.

After: the file gone; the first request writes it (`X-Publr-Built: on-visit`).

### `call:health.per_visitor`

Renamed `health.dynamic_pages`, as Health › Dynamic pages calls the list. Same input and
output; the old name answers unknown operation.

Before: `publr health per_visitor`

After: `publr health dynamic_pages`
### `sdk:Answered`
### `sdk:PageRequest.set_header`
### `sdk:PageRequest.next`
### `sdk:PageRequest.redirect`
### `sdk:PageRequest.refuse`
### `sdk:PageRequest.chosen_pairs`
### `sdk:publr.hook.request`

A request hook no longer redirects, refuses or sets any header: who may open a page is a
path gate (`.request.gates`, `request.gate`) and where a visitor goes a redirect
(`.request.redirects`, `request.redirect`), both asked for by path and failing closed. A
hook now returns `publr.Error!void`; `publr.Answered`, `request.next()`, `request.redirect`,
`request.refuse` and `request.set_header` are gone. It chooses only a dimension its plugin
declares, sets cookies only under its plugin's name with `request.set_cookie`, and its
plugin asks for the new permission `request.dimension`; without it, or without a dimension
of its own, the build fails. A hook that fails is left out of the page. Installed plugins
may have request hooks now.

Before:

```zig
fn bucket(ctx: *publr.Ctx, request: *publr.PageRequest) publr.Error!publr.Answered {
    request.set_header("Set-Cookie", "ab_test=b; Path=/; Max-Age=2592000");
    request.choose("ab_test", "b");
    return request.next();
}
```

After:

```zig
fn bucket(ctx: *publr.Ctx, request: *publr.PageRequest) publr.Error!void {
    try request.set_cookie("ab_test", "b", 30 * 24 * 60 * 60);
    request.choose("ab_test", "b");
}

// in define:
.permissions = &.{.{ .key = "request.dimension", .reason = "Shows each visitor one variation" }},
```

### `admin:/admin/settings/secrets`

Secrets moved under Settings › Security. A plugin page linking to the Secrets page links to
the new address; the old one answers 404.

Before: `<Link href="/admin/settings/secrets">Set it under Settings › Secrets</Link>`

After:
`<Link href="/admin/settings/security/secrets">Set it under Settings › Security › Secrets</Link>`

### `call:record.list`

`total` is `null` unless `count` is true. It was `0` when nothing was counted, which reads
as "no records". In Zig, `List.Out.total` is `?u32`.

Before: `publr record list --type post` answers `"total": 0` beside the records.

After: it answers `"total": null`; `--count true` answers `"total": 12`. A plugin reading
`out.total` after asking with `.count = true` reads `out.total.?`.

### `call:apps.load`

A load after which an app did not build (a template threw while its pages were built) now
fails with `NotLoaded`, saying which app and why, and is kept in `publr errors list`. It
answered `{"loaded": true}` while the app's pages answered 503. A script that loads apps and
goes on should check the exit code and stop on a failure.

Before: `publr apps load` answers `{"loaded": true}`, exit 0, and the pages answer 503.

After: `publr apps load` prints `app www did not build, so its pages answer 503: …` and
exits 2.
### `template:Publr.build.now`
### `template:Publr.request.now`
### `template:Publr.build.now`, `template:Publr.request.now`

Gone: a template reads the time as JavaScript does. `Date.now()` and `new Date()` give the
time the page is drawn, the build's for a page built ahead and the request's for a dynamic
one, in milliseconds and as a `Date`; `now()` gave text.

Before: `const at = Publr.build.now();` (`2026-09-03 14:05:09`).

After: `const at = new Date().toISOString().slice(0, 19).replace('T', ' ');`, or any
formatting `Date` offers.

### `template:Publr.build.random`
### `template:Publr.request.random`

Gone: `Math.random()` is JavaScript's own, and no longer refused. On a dynamic page it is
random per request; on a page built ahead it draws anew on every build, and loading the
app warns of it unless the line before says `// publr: random on purpose`.

Before: `const lucky = Publr.request.random(100);`.

After: `const lucky = Math.floor(Math.random() * 100);`.

### `template:Publr.build.getEntry`

Every read answers a record as a query does: its fields at the top level, then `_id`,
`_type`, `_createdAt` and `_updatedAt` (ISO times, as a query gives them), and `parent` on
a term under another. There is no `data`, no `id`, `type`, `slug`, `title`, `created_at`,
`updated_at`: `title` and `slug` are the record's own fields, read like any other. The same
holds for `getCollection`, `get`, `findOne`, `find`, `getReferences` and `getReference`,
on `Publr.build` and `Publr.request`. A record the reader may not read keeps its place as
`{ _type, _restricted: true, _reason, _message }`.

Before: `post.data.body ?? ""`, `post.id`, `post.created_at`, `Publr.build.money(product.data.price)`.

After: `post.body ?? ""`, `post._id`, `post._createdAt.slice(0, 10)`,
`Publr.build.money(product.price)`.

### `template:repeater rows`

A repeater field is its rows, each a plain object of the row's fields, as a query answers
it. A row has no `data`, no `id` and no other record keys.

Before: `{home.data.products.map((card) => <li>{card.data.title}</li>)}`.

After: `{home.products.map((card) => <li>{card.title}</li>)}`.

### `template:props.entry`

`props.entry.<name>` is gone: a component reads whatever it is passed as `props.<name>`,
a record included, and nothing checks at the call site that one was passed.

Before: `const item = props.entry.item;`.

After: `const item = props.item;`.

### `template:frontmatter`

A template's frontmatter and every `{expression}` run as JavaScript, always: what a
template means is what the same JavaScript means. The rules of the old line-by-line reader
are gone (one statement a line, `if` blocks one level deep holding only actions, a `??`
fallback on every field and prop), and so is what it did differently from JavaScript:

- `{true}` and `{false}` write nothing, as JSX does; they wrote `true` and `false`.
- `!`, `&&` and `||` give JavaScript's values: `{count || "none"}` writes the count.
- An empty text is false in a condition; a field that could be missing was true when empty.
- A value that may be null is read with `?.`: `session?.email ?? ""`, where
  `session.email ?? ""` was enough.

Some mistakes are found later than before. When an app loads, Publr still refuses unknown
`Publr.*` reads, request-only reads on `Publr.build`, a redirect outside a page, and
`call()`, `userField()`, `header()` and `cookie()` names in the wrong shape; and it renders each dynamic page once,
for a visitor nobody knows, refusing the load when one throws. A name never declared, or a
component called without what it reads, fails when the page renders: a static page in the
build, a dynamic one when a signed-in visitor or a given record reaches it.
### `sdk:field.visibility`

A field's `.visibility` takes a rule; `.restricted` and `.special` are gone and no longer
build. Administrators see a field only when its rule names their role. Definitions already
stored, and installed plugins built before, keep their meaning: `restricted` reads as its roles
plus `admin`, `special` with no roles as `plugin_only`.

Before: `.code = .{ .visibility = .{ .restricted = true } }`

After: `.code = .{ .visibility = publr.visibility.role("admin") }`, or `.roles(&.{...})`,
`.plugin_only`, `.rule("operation")`, each wrappable in `publr.visibility.unlisted(...)`.

### `call:record.get`, `call:record.list`

A field the reader may not see is still left out of the document, and is now named in
`restricted` (`record.list`: one list per record, with `documents`). A field whose rule is
`unlisted` is left out and not named.

### `call:content_type.create`, `call:content_type.update`

A type of the `settings` kind is refused (`SettingsAreNotContent`): settings are made with
`settings define` and written with `settings save`, live at once, with no record to create
or publish. A plugin declares its set with `.kind = .settings` as before, or defines it from
its code with `settings.Define`.

Before: `publr content_type create --definition '{"handle":"site","name":"Site","kind":
"settings","fields":[...]}'`, then `record create --type site` and `record publish`.

After: `publr settings define --definition '{"name":"site","label":"Site","fields":[...]}'`,
then `publr settings save --name site --values '{"phone":"..."}'`.

### `template:Publr.build.settings`

A settings set is read with `Publr.build.settings('<name>')` (`Publr.request.settings` on a
dynamic page): an object of its fields, a field never saved left out, `{}` before anything
is saved. `getEntry` and `getCollection` naming a settings set fail
(`SettingsAreReadWithPublrBuildSettings`), and the app does not build.
`getReference(set, 'field')` follows a reference field on it as on a record.

Before: `const site = Publr.build.getCollection({ type: 'site', limit: 1 })[0];`.

After: `const site = Publr.build.settings('site');`.

### `template:link /style.css`

A template that links `/style.css` (`<link rel="stylesheet" href="/style.css" />`) is refused
when the app loads. That address never answered: `public/style.css` goes in the app's
stylesheet, which every page with a `<head>` carries inline. Remove the link; a stylesheet
served as it is takes another name.

Before: `<link rel="stylesheet" href="/style.css" />` beside `public/style.css`.

After: no link, or `<link rel="stylesheet" href="/boutique.css" />` beside
`public/boutique.css`.
### `cli:<namespace> <verb>` where there is no site

A command no longer makes a database where there is none unless it changes something
(`serve`, `project init`, a write run anonymously or with `--as-admin`). A read, or a
command with `--as` or `--device`, in a folder with no `data/publr.db` (or no `--db` file)
makes nothing and fails with exit 1, saying there is no Publr site here; an unknown command
makes nothing and fails with exit 2, as it does in a site;
`--help`, `--commands`, `find` and a command's `--help` answer as before. A script that read
from a fresh folder first makes its site.

Before: `publr heartbeat check` in an empty folder made `data/` and answered.

After: it fails, `no Publr site here`; run `publr project init` (or `serve`) first.
### `call:provider.set`

Each name in `order` and `off` is now 1 to 64 characters, as a plugin's name is; a longer or
empty one is refused (`Invalid`, named at its field) instead of being kept. Names need still
not be installed.

### `call:project.set_clock`

A test site's time goes up to the end of year 9999 (`253402300799999` ms): an `at_ms` past
it, or an `ahead_ms` that reaches past it, is refused (`Invalid`, named at its field) instead
of being kept and breaking every later call. A negative `ahead_ms` is refused the same way.

### `call:plugin.enable`

The same holds for `plugin.disable`. Each of `names` is now checked to be a plugin's name (lower case letters, digits and
underscores, up to 64) before anything runs: one that is not is refused (`Invalid` at
`names`) where it was not found, or crashed when empty.
### `cli:serve --admin-url`

Without `--admin-url`, a site at a name under `localhost` gets its admin at `admin.` and that
name: `http://shop.localhost:8080` has its admin at `http://admin.shop.localhost:8080`, no
longer at `http://admin.localhost:8080`, so each local site's cookies stay on its own hosts.
A site at bare `localhost` or `127.0.0.1` keeps `admin.localhost`. The `publr` command now
starts every local site at `http://<name>.localhost` (its admin at
`http://admin.<name>.localhost`), through a router on port 80, or at those names on the
site's own port when port 80 cannot be had. A page of such a site opened at the old shared
addresses (`localhost:<port>`, `admin.localhost:<port>`) is sent to its own. Anything that
wrote a local site's address by hand writes the one `publr ls` shows.

```
Before: http://localhost:8112          http://admin.localhost:8112/admin
After:  http://shop.localhost          http://admin.shop.localhost/admin
```

### `call:branch.list`, `call:branch.create`

A branch's `review` is a whole address where the server knows its admin's: its merge review
on the live admin, which takes a person signed in to the site into the branch, signed in.
Before, it was the path alone. A caller that joined it to an address keeps working when it
joins only a value starting with `/` (a command run with no server still answers the path).

```
Before: "review": "/admin/merge/recipes/approve"
After:  "review": "http://admin.localhost:8080/admin/merge/recipes/approve"
```

### `http:/admin/build`

Build is one box for every way of building. `?tool=<tool>` no longer shows a tool's setup
steps there (they stay on Settings › Devices, `/admin/settings/devices?tool=`); Build's
Connect an agent… gives the prompt that sets one up. `?kind=<preset>` puts a kind from
`preset list` in the box. Building here is chosen in the box's Build with picker, and the
box posts to `/admin/ai/ask` as before. `/admin?tool=<tool>` now leads to Settings › Devices
with the tool, and `/admin?kind=<preset>` to Build with the kind.

```
Before: <a href={admin + "/build?tool=claude_code"}>
After:  <a href={admin + "/settings/devices?tool=claude_code"}>   (setup steps)
        <a href={admin + "/build?kind=website"}>                    (what to build)
```

### `http:/admin`

The admin's Overview is gone. `/admin` leads on to Content (`/admin/content`), and the
building it held moved to Build, `/admin/build`, a rail item after Media: connecting a
tool, the prompt while a model provider is connected, the tools connected and the earlier
conversations. Its "Waiting for you" and "Recent changes" went with it; the changes are in
Settings › System › Activity. Words handed over to build with go to Build: `/admin?ask=…`
(with `page=` or `tool=`) leads there with its query, so old links keep working, but a
link made now names Build. The rail's Overview and Design items are gone too; the design
pages stay at their addresses.

```
Before: <a href={admin + "?ask=" + encodeURIComponent(words)}>
After:  <a href={admin + "/build?ask=" + encodeURIComponent(words)}>
```

### `sdk:Host.SignInProvider`
### `sdk:Host.sign_in_problem`
### `sdk:Host.Claims`
### `sdk:Host.Callback`
### `sdk:Host.Authorize`
### `sdk:Host.FromRequest`
### `sdk:Host.sign_in_provider`
### `sdk:host.sign_in_provider`

Removed: a plugin lists its sign-in providers in `define`, built-in or installed alike, and
each step is one of its own operations on the shapes in `publr.sign_in` (`Callback` in,
`Claims` out for `exchange`; `Authorize` in, `Location` out for `authorize`; `Offer` in,
`Available` out for `available`; `Header` in, `Read` out, and `Claims` in, `Member` out, for
a proxy's `from_request`). `publr.Host.SignInProvider`, `Claims`, `Callback`, `Authorize`,
`FromRequest` and `sign_in_problem` are gone with it. An exchange that calls out uses
`ctx.call(publr.operations.http.Fetch, …)`, allowed only while it runs.

Before:

```zig
fn extend(host: *publr.Host) publr.Error!void {
    try host.sign_in_provider(.{ .name = "github", .label = "GitHub", .icon = icon,
        .available = &available, .authorize_url = &authorize_url, .exchange = &exchange });
}
```

After:

```zig
pub const plugin = publr.plugin.define(manifest, .{
    .operations = &.{ Available, Authorize, Exchange },
    .sign_in_providers = &.{publr.SignInProvider{ .name = "github", .label = "GitHub",
        .icon = icon, .available = Available, .authorize = Authorize, .exchange = Exchange }},
});
```

### `sdk:ExchangeCtx`
### `sdk:ExchangeCtx.fetch`
### `sdk:ExchangeCtx.now`
### `sdk:ExchangeCtx.arena`
### `sdk:ExchangeCtx.print`
### `sdk:ExchangeCtx.log`
### `sdk:publr.ExchangeCtx`

Removed: an exchange is an operation and runs with `*publr.Ctx`. Its fetch is
`ctx.call(publr.operations.http.Fetch, request)`; `ctx.print`, `ctx.arena` and `ctx.log`
are as before.

### `sdk:Ctx.start_session`
### `sdk:Ctx.Session`
### `sdk:ctx.start_session`

Removed, with `publr.Ctx.Session`. A plugin that vouches for someone is a sign-in provider:
it makes a one-time link with `identity.sign_in_link` (`{ provider, value }`), and its
`exchange` answers who `value` is; core finds the account and starts the session at
`/auth/<provider>/callback?code=…`.

### `template:Publr.build.money`

`money(price)` writes the amount the way `money text` does: in the site's default currency
when the field holds it, else in the field's first. Until a plugin names the site's
currencies it writes the amount with its code (`EUR6.50`) where it wrote nothing, and
`money(price, 'EUR')` takes any ISO 4217 code. A page that wanted nothing there checks the
field first.

### `template:Publr.t`

A message is looked up in the words of whoever wrote it: in a plugin's view, component or
`.publr` component, its own translation plugin's (`language_<plugin>_<locale>`), then core's
(`language_publr_<locale>`), then the English as written; never another plugin's. Two
plugins writing the same English ("Default") each show their own translation. The compiler
writes each `Publr.t`, `Publr.tn` and `Publr.tx` of a plugin's module as `Publr.dt`,
`Publr.dtn` and `Publr.dtx` with the plugin's name first; an app's own words are the app's.
The page's catalogue (`globalThis.__publr_messages`) holds each domain's messages apart:
`{ rule, domains: { <domain>: { <message>: forms } } }`, where it held one `messages` map.

### `sdk:ctx.t`

`ctx.t`, `ctx.tn` and `ctx.locale(…)` look up the words of the plugin whose code runs, then
core's; a message only another plugin translates stays in English. `ctx.translate(label)`,
for another plugin's words kept as text, still looks in every plugin's.

### `host:publr_translate`

The message an installed plugin asks for carries its domain (`wire.Message.domain`, empty
for the plugin's own) and whether it is another plugin's words (`anywhere`): rebuild
installed plugins with this release's SDK.

### `call:health.choose_translation`
### `call:health.translations`

Removed, with `call:health.choose_translation` and the `translation_choices` setting: each
plugin's words are its own translation plugin's, so no two translations of a message can
disagree, and a site's own words (an app's `i18n/<locale>.po`) are the app's alone. `health
count` counts broken references only. Site Health › Translations shows coverage.

### `call:user.language`

The answer no longer carries `chosen_translations`.

### `sdk:plugin name connection`

`connection` is a core namespace now (a plugin's OAuth connections: `connection.list`,
`connection.remove`), so no plugin may be named `connection`. Rename such a plugin; nothing
else changes.

### `call:record.reach`

`reason` has a new value, `sign_in`: a live record whose access is closed to someone not
signed in. `access` now means signed in without access. The answer carries `message`, what
to show in its place. A `switch` on `Reason` needs a `sign_in` arm; restricted entries in
GROQ and templates carry `message` too.

```zig
// Before
.access => show("Not readable here"),
// After
.sign_in, .access => show(reach.message),
```

### `call:record.list`

A visitor or a member listing a type whose default is not anyone no longer gets `NotFound`:
the list holds the records access opens to them, none when it opens none. GROQ naming such a
type answers what is open instead of refusing. Records are kept per record now, by access
rows and each type's default (`access` in the definition, `.access` on `record.define`).

### `call:media.file`

A private file reaches staff whose roles read the library and whoever access opens it to;
any other signed-in account no longer downloads it. Only a file open to anyone is answered
`private: false` and cached for good. To hand a file to one customer, give them access to it.

```zig
// After
try ctx.call(publr.operations.access.Give, .{ .record = file_id, .who = "person:u_ann" });
```

### `config:roles`

Core's `editor` and `contributor` roles grant `access.*` but `access.set_site`. A site that
copied the editor's grants into a role of its own adds `access.*` by hand to let it change
who content is open to.

### `sdk:publr.plugin.Translation`

A plugin ships its words in English and its template, `i18n/<plugin>.pot`, never a
translation: `.translations` on a regular plugin fails the build and is refused at install.
Each language of each plugin is a translation plugin of its own, `language_<plugin>_<locale>`,
whose manifest names what it translates and its language, and which brings one PO file and
nothing else. `Translation.domain` and `Translation.official` are gone: what a file
translates is its plugin's `.translates`.

```zig
// Before, plugin `orders`
.translations = &.{.{ .locale = "pl", .label = "Polski", .po = @embedFile("i18n/pl.po") }},
// After, plugin `language_orders_pl`, its own folder
const manifest: publr.Manifest = .{
    .name = "language_orders_pl",
    .version = "0.1.0",
    .translates = "orders",
    .locale = "pl",
};
pub const plugin = publr.plugin.define(manifest, .{
    .translations = &.{.{ .locale = "pl", .label = "Polski", .po = @embedFile("i18n/pl.po") }},
});
```

### `plugin:language_pl`

The Polish pack is split by whose words it holds: `language_publr_pl` (core's words and the
Polish grammar) and one `language_<plugin>_pl` for each plugin it translated
(`language_orders_pl`, `language_tax_pl_pl`, …), each requiring the plugin it translates and
`language_publr_pl`. Install `language_publr_pl`, then Settings › Plugins › Translations ›
"Install Polski for all plugins" (`publr plugin install_language --locale pl`), and remove
`language_pl`.

### `sdk:Manifest.name`

A plugin's name is up to 64 characters (was 32), and the names a plugin owns grow with it:
roles, types of user, dimensions, sign-in providers, providers, statuses and field kinds up
to 96, secrets up to 96, operation names up to 113, content type handles up to 128.

### `sdk:plugin.define`

Every name a plugin registers where the whole site shares names carries the plugin's name:
its name, or its name, `_` and more. Roles (`.roles`), types of user (`.user_types`),
providers (`.register_providers`), a sign-in provider (`host.sign_in_provider`), dimensions
(`.name`, `.param`, the field option's and the read option's `.name`), and the query
parameters and cookies in `.request`. A secret takes the plugin's name in capitals
(`SHOP_KEY`), a record's `.url` is `shop` or `shop/...`, a redirect's `.prefix` `/shop/...`.
A name under a longer plugin's name is that plugin's (`shop` can't use `shop_extra_tag` while
plugin `shop_extra` is there), and core's roles `admin`, `editor` and `contributor` are no
plugin's. A plugin that breaks this no longer builds, and an installed one is refused at
install and at enable.

```zig
// Before, plugin `shop`
.roles = &.{.{ .name = "customer", .label = "Customer" }},
// After
.roles = &.{.{ .name = "shop_customer", .label = "Customer" }},
```

### `sdk:Ctx.mod`

A plugin applies its own mods only, named `<plugin>.<name>`: `ctx.mod` with another name
is refused (`NotOwnMod`).

### `sdk:Ctx.emit`

A built-in plugin emits its own events (`<plugin>.<event>`) and those a key lets it
(`messaging.email`), as an installed one does: any other, a core event included, is not
emitted, and the log says so.

### `sdk:Host.table`

A table's schema is one `CREATE TABLE` of the table's name and `CREATE INDEX` statements on
it, each index named under the plugin (`shop_items_name`); anything else fails the build.

## 0.9.1 (2026-11-28)

## 0.9.0 (2026-11-28)

### `http:/admin/styles.css`

The admin's own files moved under one versioned folder, `/admin/assets/<version>/`, and
browsers keep them for a year: the stylesheet, `stores.js`, `class-book.js`, the PublrJS
runtime (`publr.js`, `publr-operations.js` and the rest) and the block editor
(`editor/...`, was `/admin/editor/...`). An installed plugin's views' script is at
`/admin/assets/<version>/plugin/<name>/stores.js` (was `/admin/plugin/<name>/stores.js`);
its built `../../publr.js` import still reaches the runtime, so no plugin needs building
again. The old addresses answer 404. A page drawn with the admin's layouts gets the new
addresses itself; markup that linked the old ones takes the folder from
`Publr.request.admin.assets`.

```
Before: <link rel="stylesheet" href="/admin/styles.css">
After:  <link rel="stylesheet" href={Publr.request.admin.assets + "/styles.css"}>
```

### `http:/_publr/member`

The pass that carries a staff person from the admin's host to the site's host is the staff
pass: its address is `/_publr/staff` and its cookie `publr_staff_<mark>` (was
`publr_member_<mark>`). `/_publr/member` answers as any other address of the site. Staff on a
site's host lose the toolbar there once the release is deployed, until they next open a page
from the admin, which gives them the new pass; their admin sign-in is unchanged. A page or
script that linked to the old address or read the old cookie uses the new ones.

```
Before: /_publr/member?pass=<pass>&path=<address>   cookie publr_member_<mark>
After:  /_publr/staff?pass=<pass>&path=<address>    cookie publr_staff_<mark>
```

### `sdk:Host.Databases`

`publr.Host.Databases.open` is a built-in plugin's alone: an installed build that calls it no
longer compiles (it was never handed a `Databases` to open one with). Built-in plugins call it
as before.

### `sdk:Host.FromRequest`

A proxy sign-in provider's rule for someone the proxy lets through with no account is
`organization_member` (was `new_member`); what it takes and answers is unchanged.

```zig
// Before
.from_request = .{
    .header = header,
    .read = &read,
    .new_member = &new_member,
},
// After
.from_request = .{
    .header = header,
    .read = &read,
    .organization_member = &organization_member,
},
```

### `call:auth_iap.save_settings`

`auth_iap.read_settings` and `auth_iap.save_settings` name the choice `organization_members`
(was `new_members`); its values (`none`, `waiting`, `role`) and a site's saved choice stay.

```
Before: { "new_members": "role", "role": "editor" }
After:  { "organization_members": "role", "role": "editor" }
```

### `sdk:operations.user.visitors`

The two ladders of accounts are staff and members: a role a type of user gives is a member
role. The file holding `user.sign_up` and `user.request_reset` is `members`; the operations
and their names are unchanged.

```zig
// Before
const sent = try ctx.call(publr.operations.user.visitors.SignUp, in);
// After
const sent = try ctx.call(publr.operations.user.members.SignUp, in);
```

### `sdk:Ctx.as_system`

`ctx.as_system()` left `Ctx`: `publr.Ctx` is the same for built-in and installed plugins, and
calling as Publr itself is a built-in plugin's alone. It is `publr.Host.as_system(ctx)`. Work
the plugin's own grants cover is `ctx.as_plugin()`, open to every plugin: calls as the plugin
with no person behind them, held to its grants.

```zig
// Before
const system = try ctx.as_system();
// After
const system = try publr.Host.as_system(ctx);
// Or, where the plugin's grants cover the calls
const alone = try ctx.as_plugin();
```

### `sdk:Ctx.database`

`ctx.database()` is `publr.Host.database(ctx)`.

```zig
// Before
try ctx.database().exec("INSERT INTO notes_seen (note, at) VALUES (?, ?)", .{ note, at });
// After
try publr.Host.database(ctx).exec("INSERT INTO notes_seen (note, at) VALUES (?, ?)", .{ note, at });
```

### `sdk:Ctx.io`

`ctx.io()` is `publr.Host.io(ctx)`. A route's `context.io()` is unchanged.

```zig
// Before
ctx.io().random(&raw);
// After
publr.Host.io(ctx).random(&raw);
```

### `sdk:Ctx.mark_copy`

`ctx.mark_copy()` is `publr.Host.mark_copy(ctx)`.

### `sdk:Ctx.reload_plugins`

`ctx.reload_plugins()` is `publr.Host.reload_plugins(ctx)`.

### `sdk:Ctx.may`

`ctx.may(Operation)` compiles in an installed plugin too, and a built-in plugin's answer is
held to its grants as its call is: what a permission names and the plugin does not hold is
false, whoever it runs for. Nothing to change unless a built-in plugin offered an action its
grants never let it call.

### `sdk:Ctx.failure_message`

`ctx.failure_message()` compiles in an installed plugin too and answers the refusal's words,
as compiled in. Nothing to change.

### `sdk:content_type`

`publr.content_type` names a definition's types: `Def` (what `content_type.get` and
`taxonomy.get` answer and `content_type.create` takes), `Kind`, `Shared`, `Menu`, `View`,
`Classified`, `NounForms`, `NounForm`, `EditorConfig`, `Flow`, `Transition`, `Who`,
`Changed`, `Group` and `Presentation`; `publr.field.Def` and `publr.field.Wrapped` are a
field's. They are plain values: core's helpers over them are not part of them.

### `call:content_type.validate`

`content_type.validate`, `taxonomy.validate` and `custom_fields.validate` take a definition
as a value. Sent as JSON (REST, the CLI, MCP), a definition that is not a definition's shape
(a field of the wrong type, a key no definition has) is refused as invalid input, as any
other operation's input is, instead of answering one problem, "definition is not valid JSON
for a definition". Every other problem is listed as before.

```sh
# Before: {"valid":false,"problems":[{"path":"","message":"definition is not valid JSON ..."}]}
# After: the call is refused as invalid input
publr content_type validate --definition '{"handle":"x","name":"X","fields":3}'
```

### `sdk:Ctx.state`

`ctx.state(Plugin)` is `publr.Host.state_of(ctx, Plugin)` (`host.state(State)` still
registers it; a route's `context.state(Plugin)` and `serve.state(Plugin)` are unchanged). It
answers null where the call runs with no states made (a plugin's examples, a command with no
server) instead of stopping the process; `publr.testing.Site` makes every plugin's state, so
a test reaches it. A plugin answers what it did before it had a state: null,
`error.Unavailable`, a default.

```zig
// Before
const port = ctx.state(Sampler).port;
// After
const state = publr.Host.state_of(ctx, Sampler) orelse return error.Unavailable;
const port = state.port;
```

### `sdk:job.define`

A built-in plugin's jobs (`publr.job.define`, `define_recurring`, their `on_failure` and
`on_conflict`), its `on` hooks run from the queue, and its operations Publr's own queued work
calls (a messaging or AI provider) run as the plugin itself: the caller `ctx.as_plugin()`
makes, its grants, no account and no roles, judged so everywhere, as an installed plugin's
always were. Before, they ran as Publr itself, held to the plugin's grants only for what a
permission names, and Publr's standing decided the rest (operations no permission names,
policies asking who calls, `ctx.caller().system`). A plugin's code another plugin's code
calls runs as itself too, for the same person: its own grants, never its caller's. Installed
plugins are unchanged. A step that needs more declares the grant it uses, or goes through
`publr.Host.as_system(ctx)` when no grant can name the operation.

```zig
// Before: a job reading the roles, as Publr itself
fn tidy(ctx: *publr.QueueCtx) publr.Error!void {
    const roles = try ctx.call(publr.operations.role.List, .{});
    _ = roles;
}
// After: `role.list` is in `permission.never`, so the job asks for Publr's standing
fn tidy(ctx: *publr.QueueCtx) publr.Error!void {
    const system = try publr.Host.as_system(ctx.base);
    const roles = try system.call(publr.operations.role.List, .{});
    _ = roles;
}
```

### `sdk:Host.bootstrap`

A built-in plugin's `bootstrap` runs as the plugin itself, as its jobs and `on` hooks do
(`sdk:job.define`): the caller `ctx.as_plugin()` makes, with its grants, no account and no
roles, judged so by every check (an operation's `authorize`, the permissions, the site's
policies, `ctx.may`). Its internal records are its to read and write, and
`publr.Host.as_system(ctx)` and `ctx.as_person()` answer it (they refused before). Before, it
ran as Publr itself, held to its grants only for what a permission names. A bootstrap that
set `ctx.plugin` itself drops that; one that calls something its grants do not reach declares
the grant, or calls it through `publr.Host.as_system(ctx)` when no grant can name it (an
operation in `permission.never`, or one no permission names).

```zig
// Before
fn bootstrap(ctx: *publr.sdk.Ctx) publr.sdk.Error!void {
    ctx.plugin = "cloud";
    _ = try SDK.dispatch(ctx, identity.Configure, .{ .open_sign_up = "customer" });
}
// After
fn bootstrap(ctx: *publr.Ctx) publr.Error!void {
    const system = try publr.Host.as_system(ctx);

    _ = try system.call(identity.Configure, .{ .open_sign_up = "customer" });
}
```

### `sdk:Ctx.as_person`

A call made through `ctx.as_person(person)` is the person's own call, made by the plugin's
code: what a permission names, the plugin's grants decide (unchanged); the site's answer for
an operation (`operation authorize`, an operation's `authorize`) judges the person's roles,
and `signed_in` admits them; a core operation no permission names (`device.offer`, rail
pins, removal lists) is decided by the person's roles, as if they were signed in. What no
grant reaches stays refused (`permission.never`: sessions, passwords, identities, a
person's conversations), and so do the steps only the person's own hand takes: approving or
denying a device (`device.request`, `device.approve`, `device.deny`). `ctx.caller()` reads
`signed_in()` and the person's roles. An installed plugin relaying a call is unchanged.

```zig
// Before: refused, `device.offer` wanted a signed-in caller
const offered = try (try ctx.as_person(member)).call(device.Offer, .{ .scope = "publish" });
// After: the member's own offer
const offered = try (try ctx.as_person(member)).call(device.Offer, .{ .scope = "publish" });
```

### `sdk:Ctx.grant`

`ctx.grant(key)` answers `publr.Ctx.Grant` (`on`, `drafts`, `private`, `internal`,
`publish`, `domains`, and `publr.Ctx.Grant.off`), defined publicly. It no longer carries
`of`, `bits` or `from_bits`, which were core's. `ctx.make_file(type, filename)` answers
`publr.Ctx.Making` (`write`, `done`), and `done` a `publr.Ctx.Made`; the same calls as before.

```zig
// Before
const fetch = ctx.grant("http.fetch"); // core's permission_define.Grant
// After
const fetch: publr.Ctx.Grant = ctx.grant("http.fetch");
```

### `sdk:Error`

`publr.Error` no longer holds the database's own error names. Every call, record read and
write, `publr.Database` statement and definer a plugin uses answers the public set
(`Denied`, `Invalid`, `NotFound`, `Conflict`, `Throttled`, `Failed`, `Unavailable`,
`BadCredentials`, `InvalidationFailed`, `NotYet`, `OutOfMemory`): `Constraint` is now
`Conflict`; `Busy`, `ReadOnly` and `Sqlite` are `Unavailable`; `Interrupted` and `TooBig` are
`Invalid`. A plugin that names one of the old errors switches to the new name; a function a
plugin hands Publr (an operation's `run`, a hook, a job, a gate) returns `publr.Error`, not
`publr.sdk.Error`. An installed plugin built before keeps working: the old codes read as
their new names.

```zig
// Before
database.exec("INSERT ...", .{id}) catch |err| switch (err) {
    error.Constraint => return ctx.fail(.Taken, "Already there", .{}),
    else => |other| return other,
};
fn run(ctx: *publr.Ctx, in: In) publr.sdk.Error!Out { ... }
// After
database.exec("INSERT ...", .{id}) catch |err| switch (err) {
    error.Conflict => return ctx.fail(.Taken, "Already there", .{}),
    else => |other| return other,
};
fn run(ctx: *publr.Ctx, in: In) publr.Error!Out { ... }
```

### `sdk:Host.app_picker_segment`

`host.app_picker_segment` takes the plugin's view and a function answering its props, no
longer a function given core's admin session that draws a node itself. Core draws the view
and fills `attached`, `apps` and `csrf` when its props have them.

```zig
// Before
try host.app_picker_segment(admin.app_picker_segment); // fn (*const Session, bool, ?Node) !?Node
// After
try host.app_picker_segment(views.EnvironmentSwitcher, switcher_props); // fn (*publr.Ctx, bool) !?Props
```

### `sdk:Host.Serving`

`publr.Host.Serving` has no `project`. What a plugin did with it is on `serve.served()`, a
`publr.Host.Server` a `State` may keep: `system(arena)` (the system's `*publr.Ctx`),
`reload_apps()`, `set_session_cookie(name)`. Every session ends with
`ctx.call(publr.operations.sign_in.EndSessions, .{ .everyone = true })` (new,
`user.end_sessions`), replacing `publr.store.sessions.destroy_every`/`destroy_all`.
Another copy's database opens with `process.databases().open(memory, path)`, a
`publr.Host.Database` (`close(memory)` when done), replacing `publr.db.open(runtime, path)`.

### `sdk:Host.admin_pages`

A built-in plugin's own admin screens draw through `publr.Host.admin_pages`: `require`,
`accept` (a `Post` with `page` and `form`), and on the `*Page`: `ctx()`, `arena()`,
`param`, `query_param`, `screen(status, View, props, .{ .settings_path, .section_page })`,
`fail`, `message`, `csrf_token`, `translated`; `query_value` and `time_text` beside them.
They replace `publr.admin.require`/`accept`/`screen`/`fail`/`param`/`query_param`/
`message`/`query_value`/`time_text`, and `registry.SDK.dispatch(&session.ctx, …)` becomes
`page.ctx().call(…)`.

### `sdk:Host`

`publr.Host` is defined in `src/publr/extend/`, with every type its seams take and give:
`publr.Host.Route`, `OperatorCommand`, `Handler`, `Stream`, `Request`, `Response`,
`Context`, `Status`, `HttpError`, `Policy`, `PolicyRequest`, `PolicyGrant`, `Gate`,
`Delivery`, `Verdict`, `Refusal`, `SignInProvider`, `Claims`, `Callback`, `Authorize`,
`FromRequest`, `Command`, `Serving`, `Process`, `Database`, `Statement`, `AdminBrand`,
`timed`. Nothing a seam hands over is core's any more:

- A route's or operator command's handler takes `*publr.Host.Request`,
  `*publr.Host.Response` and `*publr.Host.Context` (no longer `publr.http`'s). Who sent the
  request is `try context.caller(request, response)`, a `*publr.Ctx` (it replaces
  `publr.plugin_routes.caller_context`); the plugin's state is `context.state(Plugin)`
  (it replaces `publr.plugin_states.of`/`from`); `context.set_session(...)` replaces
  `publr.plugin_routes.set_session`. A query or form field is `request.query_param(arena,
  name)` / `request.form_field(arena, name)`. `request.method()` answers `std.http.Method`
  (`.POST`); statuses are `std.http.Status`.
- `bootstrap` runs with `*publr.Ctx`, as the system.
- A sign-in provider's `from_request.read` and `organization_member` take `*publr.Ctx`.
- A delivery gate's `Delivery.ctx` is `*publr.Ctx`, `visitor` is a caller view
  (`visitor.user_id()`, `visitor.signed_in()`).
- A policy is `fn (who: publr.Host.PolicyView, request: publr.Host.PolicyRequest) publr.Host.PolicyGrant`: the
  caller's view (`has_role`, `device`, `signed_in`), the call (`operation_name`, `kind`,
  `type_id`, `open`, `own_type`, `nested`, `delivery`), and its answer (`decision`,
  `read_only`, `types`, `own_only`, `live_only`, `public_types_only`).
- `before_command` takes `*publr.Host.Command`; `serving` takes `publr.Host.Serving`,
  whose `state(Plugin)` replaces `serve.project.plugin_states`.
- A `State`'s `init` takes `publr.Host.Process`; its `runtime` is Publr's own.
- `admin_brand` is `fn (ctx: *publr.Ctx) publr.Error!publr.Host.AdminBrand`; `sign_in_at`
  is `fn (ctx: *publr.Ctx, wanted: []const u8) anyerror!?[]const u8`, `wanted` being the
  admin page asked for.
- `publr.Database` has no `*db.Db` field and `prepare` answers a `publr.Host.Statement`
  (`bind_*`, `step`, `read`, `read_int`, `exec`, `reset`, `finalize`).

```zig
// Before
fn ping(request: *publr.http.Request, response: *publr.http.Response, ctx: *publr.http.Context) publr.http.Error!void {
    const found = try publr.plugin_routes.caller_context(request, response, ctx) orelse return;
    const state = publr.plugin_states.from(publr.project.Project.of(ctx).plugin_states.?, Plugin);
// After
fn ping(request: *publr.Host.Request, response: *publr.Host.Response, ctx: *publr.Host.Context) publr.Host.HttpError!void {
    const found = try ctx.caller(request, response) orelse return; // *publr.Ctx
    const state = ctx.state(Plugin);
```

### `sdk:field`

A field's overrides in `record.define`'s `.fields` (and a `.register_fields` group's) are
`publr.field.Overrides`, with its parts `publr.field.Validation`, `publr.field.Options` and
`publr.field.Visibility`: the same types a field's definition holds when it is read back
(`publr.field.Def`, in `content_type.get`'s answer). What a plugin writes is the same, every
option included, except `.visibility.plugin`: the plugin a restricted field belongs to is
set by Publr, and a plugin naming it fails the build. Leave it out:

```zig
// Before
.notes = .{ .visibility = .{ .restricted = true, .plugin = "quotes" } },
// After
.notes = .{ .visibility = .{ .restricted = true } },
```

### `sdk:Ctx`

`publr.Ctx` is declared once (`src/publr/ctx.zig`), the same type compiled in and installed,
and it has no fields: Publr hands a plugin a `*publr.Ctx`, a plugin never makes or reads
into one. Compiled in, `ctx.inner` (core's context) is gone; so is building a `publr.Ctx`
from a core context. Every call a plugin makes is a method, the same either way it runs.
`ctx.call_value(name, value)` now works compiled in too; `ctx.call_json`, `read_shaped` and
`call_shaped` are Publr's own and no longer on `Ctx`. `ctx.database()` is still for a
built-in plugin's tables: an installed build that calls it does not compile.
`publr.plugin.PluginCtx`, `HostApi` and `SandboxApi` are not the plugin's to name: take
`*publr.Ctx`.

A built-in plugin reads the state it keeps (`host.state`) with `ctx.state(Plugin)`.

```zig
// Before
const port = publr.plugin_states.of(ctx.inner, Sampler).port;
const plugin_ctx: publr.Ctx = .{ .inner = ctx };
try publr.sdk.stored_roles.exists(ctx.inner, role);
fn complete(ctx: *publr.plugin.PluginCtx, request: ai.Request) publr.Error!ai.Response
// After: take the `*publr.Ctx` Publr hands over; no core context behind it
const port = ctx.state(Sampler).port;
fn complete(ctx: *publr.Ctx, request: ai.Request) publr.Error!ai.Response
```

### `sdk:Ctx.caller`

`ctx.caller()` no longer carries `raw` (core's caller). Read the account and roles from the
view itself.

```zig
// Before
const account = ctx.caller().raw.user_id() orelse "";
const roles = view.raw.roles() orelse &.{};
// After
const account = ctx.caller().user_id() orelse "";
const roles = view.roles() orelse &.{};
```

### `sdk:Ctx.scope`

`ctx.scope()` answers `publr.Ctx.Scope`, the same type either way: `leave`, `keep` and `end`
as before. Its fields are Publr's own (`outer`, and `held`, an opaque handle).

### `sdk:QueueCtx`

`publr.QueueCtx` is one struct (`src/publr/queue_ctx.zig`), no longer
`Queue(Ctx)`; its `base` is the job's `*publr.Ctx`. Every method is as before;
`call_value`, `refuse` and `translate` join them.

### `sdk:ExchangeCtx`

`publr.ExchangeCtx` has no fields (`inner` and `fetcher` were core's): `fetch`, `now`,
`arena`, `print` and `log` as before.

### `sdk:Request`

An app middleware's `publr.Request` no longer has the fields `project`, `app`, `http` and
`identity`; they are behind `seen`, Publr's own. Its methods are as before.

### `sdk:auth`

`publr.auth` holds the sign-in events alone (`SignedIn` through `IdentityRefused`).
`unrefusable`, `refused` and `before_refused`, core's lists of the events a `before` hook may
not hear, are no longer in it; a plugin never needed them. Hook the events as before.

### `sdk:messaging`

`publr.messaging` holds what a plugin sends and a provider implements: the events, `Message`,
`Attachment`, `Stream`, `Header`, `Feedback`, `Channels`, `Send` and `contract`. Core's
delivery (`deliver`, `hooks`, `signed`, `carries_media`, `carries_own_files_only`,
`channel_len_max`) is no longer in it. A test that hands a message to the providers itself
reaches core's delivery until a public testing harness replaces it:

```zig
// Before
const id = try publr.messaging.deliver(&ctx, message);
// After
const id = try publr.sdk.messaging.deliver(&ctx, message);
```

### `sdk:published`

`publr.published` holds what a plugin's `@import("<plugin>")` is made of: `Interface`,
`Contract`, `Part` and `contracts`. `of`, `check`, `declared_count` and
`branches_per_declared`, the build's, are no longer in it; a plugin never called them.

### `sdk:operations.money`

`publr.operations.money` is the public file of the money operations' shapes, no longer
core's whole `operations/money.zig`. `Text`, `Texts` (with `Texts.amounts_max`), `Main` and
`Read` keep their names, inputs and answers, and calls are unchanged, as does the
`namespace` descriptor. Gone from it: the `operations` list and each operation's `run`,
which are core's.

Before: `publr.operations.money.operations`, `publr.operations.money.Text.run(...)`.
After: call the operation, `ctx.call(publr.operations.money.Text, .{ .amount = price })`.

### `sdk:operations.heartbeat`

`publr.operations.heartbeat` is the public file of the heartbeat operation's shape, no longer
core's whole `operations/heartbeat.zig`. `Check`, `version`, `echo_len_max` and `namespace`
stay; calls are unchanged. Gone from it: the `operations` list and `Check.run`, core's.

Before: `publr.operations.heartbeat.Check.run(...)`.
After: `ctx.call(publr.operations.heartbeat.Check, .{})`.

### `sdk:operations.status`

`publr.operations.status` is the public file of `status.list`'s shape. `List` and
`namespace` stay; `List.Out`'s statuses and transitions are `publr/model/status.zig`'s
`Status` and `Transition`, the same fields. Gone from it: the `operations` list,
`List.run` and core's helpers `added_statuses`, `drafts_waiting`, `known`, `find`, `find_in`
and `is_live`.

Before: `publr.operations.status.is_live(ctx, id)`.
After: read `ctx.call(publr.operations.status.List, .{})` and its statuses' `live`.

### `sdk:operations.request`

`publr.operations.request` is the public file of `request.read`'s shape. `Read`, `Touch`,
`namespace` and the new `Value` (a parameter or a cookie, before core's own) stay or come;
calls are unchanged. Gone from it: the `operations` list and `Read.run`.

### `sdk:operations.clock`

`publr.operations.clock` is the public file of `project.clock` and `project.set_clock`'s
shapes. `Clock` and `SetClock` keep their inputs and answers. Gone from it: the `operations`
list, each `run`, `offset_key` and `site_ms`, core's; a plugin reads the site's time with
`ctx.now()`.

### `sdk:operations.sign_in`

`publr.operations.sign_in` is the public file of `user.sign_in` and `user.sign_out`'s shapes.
`SignIn` and `SignOut` keep their inputs and answers. Gone from it: the `operations` list,
each `run` and `session_id_len`.

### `sdk:operations.mail`

`publr.operations.mail` is the public file of `mail.send`'s shape. `Send`, `namespace`,
`recipients_max`, `message_bytes_max` and the new `Security` (what `Send.In.security` is)
stay or come. Gone from it: the `operations` list, `Send.run`, `not_allowed` and `smtp`,
core's SMTP client.

Before: `publr.operations.mail.smtp.Security`. After: `publr.operations.mail.Security`.

### `sdk:operations.link`

`publr.operations.link` is the public file of the signed-link operations' shapes. `Sign`,
`Verify`, `RevokeAll`, `namespace` and the limits `subject_len_max`, `intent_len_max` and
`token_len_max` stay. Gone from it: the `operations` list, each `run`, `key_setting` and
`verified`; a plugin reads a link back with `ctx.call(publr.operations.link.Verify, ...)`.

### `sdk:operations.sign_on`

`publr.operations.sign_on` is the public file of the trusted sign-in operations' shapes.
`Configure`, `Status`, `Redeem` and `namespace` stay. Gone from it: the `operations` list,
each `run`, the settings' keys (`issuer_key`, `public_key_key`, `audience_key`), the limits
`issuer_len_max` and `audience_len_max`, `vouched_user` and `valid_issuer`.

### `sdk:operations.rail`

`publr.operations.rail` is the public file of the rail pins' operation shapes. `List`, `Pin`,
`Unpin`, `Pinned` and `namespace` stay. Gone from it: the `operations` list, each `run` and
`per_user_max`.

### `sdk:operations.secret`

`publr.operations.secret` is the public file of the secret operations' shapes. `List`, `Set`,
`Remove`, `Digest`, `Listed` and `namespace` stay; `Algorithm` and `Encoding` (what
`Digest.In` takes) come. Gone from it: the `operations` list, each `run`, and core's
`key_variable`, `environment_names_variable`, `value_of`, `is_set`, `Declarer`, `declarers`
and `users_of`. A plugin never holds a secret's value: it writes `{secret:NAME}` where it
goes.

### `sdk:operations.messaging`

`publr.operations.messaging` is the public file of the messaging operations' shapes.
`Feedback`, `Render`, `SetLayout`, `Value`, `List`, `Kind`, `lists_max`, `items_max` and
`namespace` stay. Gone from it: the `operations` list, each `run`, `layout_setting` and
`layout_default`.

### `sdk:operations.apps`

`publr.operations.apps` is the public file of the apps operations' shapes. `Files`, `Read`,
`Write`, `Remove`, `Load`, `Edit` (new here: it was reached only through the list), `Entry`,
`Encoding` and `namespace` stay or come. Gone from it: the `operations` list, each `run` and
`files_max`.

### `sdk:operations.view`

`publr.operations.view` is the public file of the saved views' operation shapes. `List`,
`Get`, `Create`, `Update`, `Delete`, `Saved` and `namespace` stay; `Default`, `SaveDefault`,
`ResetDefault`, `Named`, `Operator` and `Filterable`, the default views', come. Gone from
it: the `operations` list, each `run`, `name_len_max`, `query_bytes_max`, `per_user_max` and
`check_query`.

### `sdk:operations.identity`

`publr.operations.identity` is the public file of the sign-in identity operations' shapes.
`SignIn`, `Configure`, `Status`, `Link`, `List`, `Unlink`, `Providers`, `Input`,
`example_in`, `in_docs` and `namespace` stay; `Summary` and `Offered` come. Gone from it: the
`operations` list, each `run`, `open_sign_up_key`, `identity_of`, `link` and the `providers`
module (its `Providers` and `Offered` are here).

Before: `publr.operations.identity.providers.Offered`.
After: `publr.operations.identity.Offered`.

### `sdk:operations.role`

`publr.operations.role` is the public file of the role operations' shapes and events.
`List`, `Get`, `Create`, `Update`, `Reset`, `Remove`, `Listed`, the events `Created`,
`Updated`, `Removed` and `GrantDropped` with their `Changed`, and `namespace` stay; the
failures `locked`, `only_role` and `given_by_type` come. Gone from it: the `operations` list
and each `run`.

### `sdk:operations.operation`

`publr.operations.operation` is the public file of the operation operations' shapes. `List`,
`Get`, `Authorize`, `Limit`, `Who`, `Rate`, `Described`, `Grouped`, `Failure`, `Hook`,
`Detailed` and `namespace` stay. Gone from it: the `operations` list, each `run` and
`hooks_on`; read an operation's hooks from `ctx.call(publr.operations.operation.Get, ...)`.
### `sdk:operations.snapshot`

`publr.operations.snapshot` is the public file of the snapshot operations' shapes, no longer
core's whole `operations/snapshot.zig`. `List`, `Get`, `Take`, `Restore`, `Prune` and `Item`
keep their names, inputs and answers, as does the `namespace` descriptor; calls are
unchanged. Gone from it: the `operations` list and each operation's `run`, which are core's.

Before: `publr.operations.snapshot.Take.run(...)`.
After: call the operation,
`ctx.call(publr.operations.snapshot.Take, .{ .id = id, .kind = "order.completed" })`.

### `sdk:operations.flow`

`publr.operations.flow` is the public file of the flow operations' shapes. `Get`,
`Authorize`, `Add`, `Remove`, `SetOn`, `AddStatus`, `RemoveStatus` and the `Status`,
`Transition` and `Flow` they answer keep their names and fields, as does `namespace`; calls
are unchanged. Gone from it: the `operations` list and each `run`.

### `sdk:operations.content_type`

`publr.operations.content_type` is the public file of the content type operations' shapes.
`Create`, `Update`, `Get`, `List`, `Delete`, `Validate`, `Summary`, `Problem` and
`example_definition` keep their names, as does `namespace`. Gone from it: the `operations`
list, each `run`, and core's readers `find`, `find_raw`, `visible`, `visible_type` and
`brief_of`; call `content_type.get` or `content_type.list` instead.

A definition is a value of the public `publr.content_type.Def` (its fields each a
`publr.field.Def`), taken and answered as one: `Get` answers it, and `Create`, `Update` and
`Validate` take it, no longer JSON text (`publr.operation.Json`). Installed plugins get it
laid out like any other value. REST, the CLI and MCP still send and answer the same JSON
object. What reads it is the same, but the methods core's type had are gone: a flow's
`allows`, `is_live`, `find` and the rest, a visibility's `hidden()`, an editor config's
`text()`; read the fields.

```zig
// Before
_ = try ctx.call(publr.operations.content_type.Create, .{
    .definition = .{ .text = "{\"handle\":\"note\",\"name\":\"Note\",\"fields\":[]}" },
});
// After
_ = try ctx.call(publr.operations.content_type.Create, .{
    .definition = .{ .handle = "note", .name = "Note", .fields = &.{} },
});
```

### `sdk:operations.taxonomy`

`publr.operations.taxonomy` is the public file of the taxonomy operations' shapes. `Create`,
`Update`, `Get`, `List`, `Delete`, `Validate`, `Summary`, `Problem` and `example_definition`
keep their names, as does `namespace`. Gone from it: the `operations` list, each `run`, and
`find`, `visible`, `visible_type` and `brief_of`. A definition is a
`publr.content_type.Def`, answered by `Get` and taken by `Create`, `Update` and `Validate`,
as `content_type`'s are (above).

### `sdk:operations.internal`

`publr.operations.internal` is the public file of the internal-record operations' shapes and
events. `Create`, `CreateMany`, `Get`, `Save`, `SaveMany`, `FindOne`, `Find`, `Count`,
`Delete`, `Sum`, `HoldsUntil`, `Item`, `example_id`, `example_document`, the events
`Created`, `Saved` and `Deleted` with their `Changed`, and `namespace` stay; `example_item`
comes. Calls are unchanged. Gone from it: the `operations` list, each `run`, and core's
`many_max`, `clear_max`, `Target`, `drawn`, `drawn_matched`, `matching`, `scope_of`,
`reaches_other` and `TestProject`.

Before: `publr.operations.internal.Find.run(...)`.
After: `ctx.call(publr.operations.internal.Find, .{ .kind = "cart" })`.

### `sdk:operations.ledger`

`publr.operations.ledger` is the public file of the ledger operations' shapes and the
`ledger.expired` event. Every operation (`Open` through `Check`), `Step`, `StepAction`,
`HolderKind`, `Done`, `Shown`, `Line`, `Sum`, `AccountView`, `UnitLine`, the `BalanceOut`,
`HistoryOut` and `AccountsOut` answers, `Expired` and `namespace` stay; `Side`, `Differing`
and `ExpiredPayload` come. Gone from it: the `operations` list, each `run` and
`expire_job`, core's job voiding a hold at its expiry.

### `sdk:operations.device`

`publr.operations.device` is the public file of the device operations' shapes. `Start`,
`Offer`, `approve_path`, `example_device_code`, `namespace` and the `people` (`Request`,
`Approve`, `Deny`, `List`, `Update`, `Revoke`, `Item`) and `oauth` (`Authorize`, `Exchange`)
sub-namespaces stay; `Poll`, `Claim` and `Redeem` come. Calls are unchanged. Gone from it:
the `operations` lists, each `run`, and core's `device_code_bytes`, `device_code_len`,
`hash_of`, `Stored`, `insert`, `people.recently_used`, `oauth.sent_back` and
`offer.offered_name`.

Before: `publr.operations.device.people.recently_used(ctx, 5)`.
After: `ctx.call(publr.operations.device.people.List, .{ .all = true })`.

### `sdk:operations.ai`

`publr.operations.ai` is the public file of the conversation operations' shapes. `Ask`,
`Reply`, `Get`, `List`, `Stop`, `Conversation`, `Step`, `Pointed`, `steps_page`,
`example_id`, `example_prompt`, `example_conversation` and `namespace` stay; the agent's,
the providers', the set-up's, the browser's and speech's operations (`Begin`, `Record`,
`Finish`, `Providers`, `Choose`, `Catalog`, `SetUp`, `Test`, `Ready`, `Browse`, `Browsed`,
`Answer`, `Progress`, `Draft`, `Doing`, `Transcribe`) and what they answer (`Said`,
`Listed`, `Offered`, `Pending`) come. Gone from it: the `operations` list, each `run`, the
`live` module, and core's `bootstrap`, `connected`, `person_of`, `own` and
`conversation_of`.

Before: `publr.operations.ai.live.Draft`. After: `publr.operations.ai.Draft`.

### `sdk:ai.Progress`

`publr.ai.Progress` is the shape of `ai.progress` alone; its `run`, core's, is gone from it.
A provider calls it as before: `ctx.call(publr.ai.Progress, .{ .words = words })`.

### `sdk:operations.plugin`

`publr.operations.plugin` is the public file of the plugin operations' shapes. Every
operation (`List`, `Upload`, `Add`, `Enable`, `Get`, `Disable`, `Update`, `CancelUpdate`,
`Rollback`, `GrantRequest`, `Revoke`, `Deny`, `SetGrant`, `Remove`, `Data`, `EraseData`,
`RestoreData`, `LeftBehind`, `Interfaces`, `Labels`, `Surface`, `Fits`), `Choice`,
`Request`, `Summary`, `Detail`, `Added`, `Piece`, `Fate` and `namespace` stay; `Mode`,
`Left`, `Log`, `Scaffold`, `Find` and `Install` come. Calls are unchanged. Gone from it:
the `operations` list, each `run` and `contracts`, core's reading of the plugins' remotes.

### `sdk:operations.http`

`publr.operations.http` is the public file of the outgoing-request operations' shapes, no
longer core's whole `operations/http.zig`. `Fetch`, `stream` (`Stream`, `Read`), `Header`,
`Basic`, `FormPart`, `headers_max`, `body_bytes_max`, `answer_bytes_max`, `form_parts_max`
and `namespace` stay; calls are unchanged. Gone from it: the `operations` list, each `run`,
`timed` (now `publr.Host.timed`), `stream.Streams` and `stream.streams_max`, and core's
`Fetcher`, `fetch_as`, `fetcher_of`, `guard_of`, `Filling`, the failures `not_allowed`,
`not_queued` and `unreachable_failure`, and the download helpers `Downloaded`, `download`,
`public_host` and `not_public`.

Before: `const timed = publr.operations.http.timed;`. After: `const timed = publr.Host.timed;`.
### `sdk:operations.term`

`publr.operations.term` is the public file of the term operations' shapes. `Create`, `Get`,
`Save`, `Transition`, `Publish`, `List`, `Tree`, `Delete`, `DiscardChanges`, `Purge`,
`Validate`, `Node`, `namespace` and the examples' ids keep their names, inputs and answers;
calls are unchanged. `Term`, `Purpose`, `Order` and `Problem` are the public
`publr/model/document.zig` shapes (`Record`, `Purpose`, `Order`, `Problem`), the same fields.
Gone from it: the `operations` list, each `run`, and core's `domain`, `access`, `document`,
`published`, `has_parents` and `list_max`.

### `sdk:operations.user_type`

New: `publr.operations.user_type`, the shapes of `user_type.list` and `user_type.set`
(`List`, `Set`, `Listed`, `namespace`), callable as
`ctx.call(publr.operations.user_type.List, .{})`.

### `sdk:operations.project`

`publr.operations.project` is the public file of the project operations' shapes. `Init`,
`Status`, `Put`, `impact.Impact` (with `Artifact` and `artifacts_max`), `move_app.MoveApp`,
`namespace`, and `changes.all_records_key` and `changes.all_terms_key` keep their names and
shapes; calls are unchanged. Gone from it: the `operations` list, each `run`, `setup_key`,
and the rest of `changes` (the keys of records, terms and types, the hooks raising them),
which are core's.

### `sdk:operations.user`

`user.get`'s answer holds the custom field groups (`fields`) as `[]const publr.field.Def`,
the public type, no longer core's own: each group a `group` field holding its fields. What
REST, the CLI and MCP answer is unchanged. The user operations' shapes are defined in `publr/operations/user.zig` (and its `user/` files),
and `publr.operations.user` names that file: every operation, `Summary`, `Link`,
`invitation_path`, `fields`, `language`, `members`, `columns`, `types`. Core's functions are
no longer reached through it (`language.person_speaks`, `create_user`, `staff`, `summary_of`
and the rest). The language a person reads, for a message composed in their words, is
`ctx.locale(person).code` (the site's when their account names none): before
`try publr.operations.user.language.person_speaks(ctx, reader)`, after
`ctx.locale(reader).code`.

### `sdk:operations.media`

`publr.operations.media` is the public file of the media operations' shapes. Every operation
(`Upload`, `Add`, `List`, `Get`, `Update`, `Delete`, `Destroy`, `Move`, `Tag`, `File`,
`FolderDelete`, `Sync`, `Read` and those under `import`, `view`, `made`), `Item`, the
sub-namespaces' shapes and limits (`list.Folder`, `edit.Detail`, `edit.ids_max`,
`sync.Skipped`, `read.read_bytes_max`, ...) and `namespace` keep their names; calls are
unchanged. Gone from it: the `operations` lists, each `run`, `bootstrap`, `tags` (core's
folder and tag helpers), and the core helpers of each sub-namespace (`library.row_of`,
`library.save`, `upload.added`, `import.import_job`, ...).

### `sdk:operations.custom_fields`

`publr.operations.custom_fields` is the public file of the custom field operations' shapes.
`List` (with `List.Item`), `Get`, `Update`, `Validate`, `Create`, `Delete`, `Values`,
`SaveValues` and `namespace` stay. Gone from it: the `operations` list, each `run`, and
core's `Destination`.

A schema is a `publr.content_type.Def`: `Get`, `Update` and `Create` answer it, and
`Update`, `Create` and `Validate` take it, no longer JSON text (`publr.operation.Json`).
REST, the CLI and MCP send and answer the same JSON object.

```zig
// Before
.definition = .{ .text = "{\"handle\":\"profile\",\"name\":\"Profile\",\"kind\":\"component\",\"fields\":[]}" },
// After
.definition = .{ .handle = "profile", .name = "Profile", .kind = .component, .fields = &.{} },
```

### `sdk:operations.record`

`publr.operations.record` is the public file of the record operations' shapes. Every
operation (`Create`, `Get`, `Save`, `List`, `Referrers`, `Validate`, `Transition`,
`TransitionAt`, `Unschedule`, `RunScheduled`, `Reschedule`, `Publish`, `DiscardChanges`,
`Delete`, `Purge`, `SaveVersion`, `PublishVersion`, `SaveIntoScheduled`, `TransitionMany`,
`CreateMany`, `DeclineRequest`, `HoldBack`, `Shown`, `Markers`, `Helps`, `Query`, `Reach`),
`Record`, `Purpose`, `Order`, `Problem`, `Referrer`, the examples (`example_id`,
`example_changed_id`, `example_draft_id`, `example_scheduled_id`, `example_document`) and
`namespace` stay; `example_record`, `Title`, `Marker` and `Help` come. Calls are unchanged.
`List.Out.extend` is as before. Gone from it: the `operations` list, each `run`, and core's
`domain`, `access`, `document`, `fixture`, `site_side` and `list_max`.

### `sdk:operations.dimensions`

`publr.operations.dimensions` is gone: it named no operation, only core's readers of the
site's dimensions (`all`, `find`, `expanded`, `values_of`, `main`, ...), which take core's
context, and four names of `publr.dimension`.

Before: `publr.operations.dimensions.Value`, `.Member`, `.Shown`, `.values_max`.
After: `publr.dimension.Value`, `.Member`, `.Shown`, `.values_max`.

### `sdk:operations.design`

`publr.operations.design` is the public file of the design operations' shapes (part of the
part A change, its line switched now). `System`, `SaveSystem`, `Moodboard`,
`SaveMoodboard`, `Item` and `namespace` stay. Gone from it: the `operations` list, each `run` and `bootstrap`, core's.

### `sdk:plugin`

`publr.plugin` holds a plugin's registration and what its options take: `define`, `Role`,
`UserType`, `Limits`, `Page`, `Panel`, `RowAction`, `Blank`, `Translation`, `Grammar` and
`Word`, as before. Core's half of the module is no longer in it: `Bind`, `guest`, `Merged`,
`validate`, the `*_of` readers, `testing`, `state`, `depends_on`, `dimensions`,
`admin_slots`, `types`, `PluginCtx`, `ContentTypeDef`, `InternalCollection`, `Entry`,
`HookIn`, `HookOut` and the `Owned*` shapes. The rest moved before: `Route`,
`OperatorCommand`, `route`, `Process`, `SignInProvider` and `AdminBrand` are
`publr.Host.*`; a test uses `publr.testing.Site`.

```zig
// Before
pub fn route(host: *publr.Host) publr.Error!void { try host.route(publr.plugin.Route{ ... }); }
const Harness = publr.plugin.testing.Harness;
// After
pub fn route(host: *publr.Host) publr.Error!void { try host.route(publr.Host.Route{ ... }); }
var site: publr.testing.Site = undefined;
```

### `sdk:sdk`

`publr.sdk`, core's operation machinery, is no longer in `publr`. The names plugins used
through it are public: `publr.Ctx`, `publr.Error`, `publr.operation.{Json, Kind, Failure,
Problem, Docs, page_limit_max, operations_max, namespace}`, `publr.Deprecated`,
`publr.messaging`, `publr.testing.Site` (for `sdk.testing.Harness`).

```zig
// Before
const Json = publr.sdk.operation.Json;
fn run(ctx: *publr.sdk.Ctx, in: In) publr.sdk.Error!Out
// After
const Json = publr.operation.Json;
fn run(ctx: *publr.Ctx, in: In) publr.Error!Out
```

### `sdk:registry`

`publr.registry` (the registered operations and `SDK.dispatch`) is no longer in `publr`. A
test calls through `publr.testing.Site` (`site.call(Operation, who, in)`, `site.json`); a
built-in plugin finds an operation by name with `publr.Host.find_operation(name)`.

```zig
// Before
_ = try publr.registry.SDK.dispatch(&ctx, Get, .{ .id = id });
// After
_ = try site.call(Get, .admin, .{ .id = id });
```

### `sdk:model`

`publr.model`, core's model files, is no longer in `publr`. What plugins read from it is
public: `publr.role`, `publr.money` (`Entry`, `format`), `publr.currency`,
`publr.dimension` (`Pair`, `split`, `parse`), `publr.device`, `publr.app`,
`publr.sign_on_token`, `publr.files`.

```zig
// Before
const Entry = publr.model.money.Entry;
// After
const Entry = publr.money.Entry;
```

### `sdk:lib`

`publr.lib`, Publr's own libraries, is no longer in `publr`. Use `publr.environment.get`
(for `lib.environment`), `publr.html.escape`, `publr.text`, `publr.Host.timed`.

```zig
// Before
const token = publr.lib.environment.get("TOKEN");
// After
const token = publr.environment.get("TOKEN");
```

### `sdk:http`

`publr.http`, the server's HTTP types, is no longer in `publr`. A route or operator command
takes `publr.Host.Request`, `Response` and `Context`; a query or form field is
`request.query_param(arena, name)` / `request.form_field(arena, name)`; in app middleware
`request.query(name)` / `request.form_field(name)`; a field of a query string held as text
is `try publr.text.query_param(ctx, text, name)`.

```zig
// Before
const code = publr.http.Form.query_param(arena, body, "code") orelse "";
// After
const code = request.form_field("code") orelse "";
```

### `sdk:report`

`publr.report`, the server's error reports, is no longer in `publr`. A built-in plugin
reports through `publr.Host.processes.report_error`; any plugin's failure reaches the Error
log by itself (`publr.errors.Failed`).

### `sdk:store`

`publr.store`, core's SQL, is no longer in `publr`. Read and write core's data through
operations (`ctx.call(publr.operations.<namespace>.<Operation>, in)`); a built-in plugin's
own tables through `ctx.database()`.

### `sdk:cli`

`publr.cli`, the command line's adapter, is no longer in `publr`. A built-in plugin adds a
command with `publr.Host.operator_command`; every operation is a command already.

### `sdk:server`

`publr.server`, the server's modules, is no longer in `publr`. What a built-in plugin
reaches of the server is `publr.Host` (routes, middleware, `Serving`, `processes`).

### `sdk:routes`

`publr.routes`, the server's own routes, is no longer in `publr`. A built-in plugin adds
its own with `publr.Host.route`.

### `sdk:rest`

`publr.rest`, the REST adapter, is no longer in `publr`. Every operation is at
`/api/<operation>` already; code calling another Publr uses `publr.api_client`.

### `sdk:plugin_routes`

`publr.plugin_routes` is no longer in `publr`. In a route, who sent the request is
`try context.caller(request, response)` and the session is `context.set_session(...)`
(`publr.Host.Context`).

```zig
// Before
const found = try publr.plugin_routes.caller_context(request, response, ctx) orelse return;
// After
const found = try ctx.caller(request, response) orelse return;
```

### `sdk:plugin_states`

`publr.plugin_states` is no longer in `publr`. A plugin's state is `ctx.state(Plugin)`, in
a route `context.state(Plugin)`, while serving `served.state(Plugin)`.

```zig
// Before
const state = publr.plugin_states.from(publr.project.Project.of(ctx).plugin_states.?, Plugin);
// After
const state = ctx.state(Plugin);
```

### `sdk:plugin_hooks`

`publr.plugin_hooks`, the server's running of plugin hooks, is no longer in `publr`. A
plugin declares hooks with `publr.before`, `publr.after`, `publr.on` and `publr.hook.*`.

### `sdk:admin`

`publr.admin`, the admin adapter, is no longer in `publr`. A built-in plugin's admin pages
use `publr.Host.admin_pages` (`require`, `accept`, `Page.screen`, `ctx()`, `compare`,
`row_actions`, `Page.route_of` for which route of an app draws a URL).

```zig
// Before
const core: *const publr.admin.Session = @ptrCast(@alignCast(session));
const matched = core.project.find(app_name).?.program.?.match(url);
// After
const pattern = page.route_of(app_name, url);
```

### `sdk:project`

`publr.project`, the server's running project, is no longer in `publr`. A plugin's state is
`ctx.state(Plugin)`; another copy's database is `publr.Host.Process.databases()`.

### `sdk:split`

`publr.split`, the server's admin-origin split, is no longer in `publr`; a plugin never
needed it.

### `sdk:apps`

`publr.apps`, the apps adapter, is no longer in `publr`. An app's middleware takes
`publr.Request` and answers `publr.Response`; a hook on apps loading is
`publr.after(publr.AppsLoaded, run)`.

### `sdk:template`

`publr.template`, the template compiler, is no longer in `publr`; a plugin never needed it.
Pages are `.publr` templates in an app; a plugin's own pages are views
(`publr.views.render`).

### `sdk:serve`

`publr.serve` is no longer in `publr`. A built-in plugin hears the server start through
`publr.Host.Serving` (`served()`: `system`, `reload_apps`, `set_session_cookie`).

### `sdk:build`

`publr.build`, the static build, is no longer in `publr`; a plugin never needed it.

### `sdk:plugin_sdk`

`publr.plugin_sdk` (`publr plugin sdk`) is no longer in `publr`; it is a command.

### `sdk:plugin_build`

`publr.plugin_build` (`publr plugin build` and `prepare`) is no longer in `publr`; it is a
command.

### `sdk:plugin_check`

`publr.plugin_check` (`publr plugin check`) is no longer in `publr`; it is a command.

### `sdk:operator`

`publr.operator`, the operator's commands, is no longer in `publr`. A built-in plugin adds
one with `publr.Host.operator_command`.

### `sdk:database`

`publr.database` (`publr db`) is no longer in `publr`; it is a command. A built-in plugin's
own tables are `ctx.database()` (`publr.Database`).

### `sdk:bundle`

`publr.bundle`, a site's archive, is no longer in `publr`; it is the `publr site` commands.

### `sdk:gate_backup`

`publr.gate_backup`, the backup before an update, is no longer in `publr`; a plugin never
needed it.

### `sdk:update`

`publr.update`, updating Publr, is no longer in `publr`; it is `publr upgrade` and the
operations `publr.operations.update`.

### `sdk:agents`

`publr.agents`, the agents' guide, is no longer in `publr`. A built-in plugin hands it out
with `publr.Host.agents_guide`.

### `sdk:apps_load`

`publr.apps_load` (`publr apps load`) is no longer in `publr`; a hook on apps loading is
`publr.after(publr.AppsLoaded, run)`.

### `sdk:seed`

`publr.seed`, a new site's first records, is no longer in `publr`; a plugin's own first
records are made by its `bootstrap` (`publr.Host.bootstrap`).

### `sdk:clone_pack`

`publr.clone_pack`, `publr clone`'s packing, is no longer in `publr`; it is a command.

### `sdk:queue_worker`

`publr.queue_worker` (`publr queue-run`) is no longer in `publr`. A plugin queues work with
`ctx.enqueue(Job, in)` and `publr.job.define`.

### `sdk:queued_jobs`

`publr.queued_jobs`, the queue's passes, is no longer in `publr`. A plugin queues work with
`ctx.enqueue(Job, in)`; a test runs it with `site.drain()` (`publr.testing.Site`).

### `sdk:agent_script`

`publr.agent_script`, the agent's script runner, is no longer in `publr`; a plugin never
needed it.

### `sdk:agent`

`publr.agent` (`publr agent`) is no longer in `publr`; it is a command.

### `sdk:db`

`publr.db`, core's database library, is no longer in `publr`. Only Publr Cloud's plugins used
it, to read core's tables with SQL; they read them through operations now. A built-in
plugin's own tables are `publr.Host.database(ctx)`. Anything the project stores is read as
`project.put` takes it with `project.get`, definitions with `content_type.get` and
`taxonomy.get`; another copy of the site, opened with `publr.Host.Databases.open`, is read
the same way through `publr.Host.as_plugin_on(ctx, database)`.

```
Before: var select = try connection.prepare("SELECT ... FROM records WHERE id = ?1");
After:  const read = try ctx.call(publr.operations.project.Get, .{
            .kind = "record",
            .ids = &.{id},
        });
```

### `sdk:testing.Site`

`publr.testing.Site` no longer has the fields `harness` and `states`, core's own test site
and its plugin states; they are behind `held`, Publr's own. Its methods are as before; a test
that read them calls `site.ctx(who)`, `site.call`, `site.drain()` and `site.databases()`.

## 0.8.4 (2026-11-26)
