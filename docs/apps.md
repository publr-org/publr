# Apps

A Publr project is one binary, one database and one domain. What visitors see comes
from its **apps**: a marketing site, a newsletter, a members area, a product people
pay for. Each app is a folder of templates, read by the running server from the project's
`apps/` folder, and each is a frontend over the same plugins, which hold the data and the
operations. Two
domains, or two separate sets of accounts, are two projects.

An app is static first: `publr build` writes every page to a file, `publr serve` serves
the files, and every publish rewrites exactly the files it affects. What must be fresher
than a file is an **island**: a fragment of a page fetched after the page loads,
rendered at build or per request. Templates and generated client code live in the
binary; public files stay on disk.

A project with no apps is valid: `/` opens the admin. A new site gets Publr's starter when
Publr first sets it up and its folder has no `apps/`: one app at the root (`apps/www`), then
the site's own to change or delete; an empty `apps/` (the `publr` command's `new
--admin-only` makes one) means it starts with none. A project may also start from a preset
(a website, a SaaS, a multi-tenant product) or from scratch.

## An app

```
apps/www/
  app.zon                  its name, where it is mounted, its design tokens, who may sign in
  content/                 the routes: one page per file
    index.publr            /
    posts/index.publr      /posts
    posts/[slug].publr     /posts/<slug>, one page per live post
    visit.dynamic.publr    /visit, rendered per request
    feed.xml.publr         /feed.xml, served as XML
    about.md               /about, written in Markdown
    404.publr              every unmatched path
  layouts/, components/, dynamic/   templates the pages import; the names are the app's own
  interactive/*.ptsx       PJSX components with client state (optional)
  public/                  served as-is at the mount: public/robots.txt is /robots.txt
                           (style.css goes in the stylesheet instead, never at /style.css)
  middleware.zig           runs before every request for the app (optional; see Middleware)
```

Only `content/` means anything to the engine: its files are pages, and `[slug]` in a
name is a route parameter. A page is a `.publr` template or a `.md` file (see Markdown
pages); a `.md` file anywhere else, such as a README, is not read. Every other folder holds templates a page imports.
`public/` and `interactive/` are not templates. An app with no templates at all is
valid: its `middleware.zig` answers every request (a webhook receiver, an API facade).

A page is HTML unless its name says otherwise: the extension before `.publr` names the
type it is served as. `feed.xml.publr` is `/feed.xml`, served as `application/xml`;
`.rss`, `.atom`, `.json`, `.txt`, `.csv`, `.ics`, `.webmanifest`, `.css`, `.js` and `.svg`
work the same way (`feed.xml.dynamic.publr` and `feed.xml.isr.publr` too). Such a page
has no HTML rules: `<link>` and `<meta>` hold content as in RSS, and in a JSON, text or
CSV page an expression is written as it is, not escaped (build JSON with
`JSON.stringify`). The build writes such a page as its own file (`feed.xml`, not
`feed.xml/index.html`), so the build folder serves right from any static host; a public file
at the same path fails the build. The sitemap lists only HTML pages.

A `[slug]` page is built for every live record of the type its `getEntry()` reads. `where`
leaves some out, such as a page another template already draws at `/`:

```astro
---
const page = Publr.build.getEntry({ type: 'page', where: 'layout != "home"' });
---
```

A record it leaves out has no built page, its address answers 404, and neither the sitemap
nor another page's language links name it. When a save makes it stop matching, its page goes;
when it matches again, the page is back. In a site with languages each one is asked in its own
values. `where` is a GROQ filter, as between the brackets of `query('*[…]')`. It is one text
in the template or in a helper the page calls, and it reads the record's own fields only: no
other record (`*`, `->`), parameter (`$`) or `now()`, since those change without a save of the
record. A condition that cannot be used fails `publr apps load`, naming the template.

The templates alone decide which records have pages: a content type has no setting for it. The
admin's editor reads them too, and shows the page's address around the record's slug, in each
language. With several routes for one type it is the first that keeps the record: the record's
own app before the others, then by the route's path. No address means no page.

### Templates the apps share

An import may leave the app, by `../`, to any template in the project's apps folder:
another app's, or one in a folder of shared templates, a folder there with no `app.zon`.

```
apps/
  shared/components/navbar.publr      no app.zon: templates any app imports
  www/layouts/base.publr              import Navbar from '../../shared/components/navbar.publr'
  waitlist/layouts/base.publr         import Base from '../../www/layouts/base.publr'
```

What an app imports from outside joins it, with what that imports in turn: its classes
reach the app's stylesheet, and changing it rebuilds every app that imports it. An
import never leaves the apps folder.

`serve` reads every folder under `apps/` that has an `app.zon`: `--apps <dir>` when named,
else the project's own `apps/` beside where Publr runs, else where the build's apps came from
(a binary built from a preset reads the preset's), checking what the build used to check (names, mounts, roles, templates), and
a running `serve` watches the folder and loads the apps again, within half a second, whenever
a file in it changes; `publr apps load` does the same at once and says how it went. A
change that does not compile is refused and the apps loaded before keep serving. A changed
or new template is served as soon as it loads, never after a rebuild. What still needs compiling comes
from a build of Publr: `-Dapps=<dir>` compiles that folder's apps in, and an app of the
same name takes its interactive components and middleware from there; an app the build
does not have may have no middleware, and its interactive components are built by `publr apps
load` and `publr serve` (see Interactive components). With no `apps/` folder, `serve` serves the build's own.
`-Dapps-max` (32 by default) bounds how many apps a project holds. A template that does not load fails
`publr build`, naming the app, the template and the construct. `publr serve` keeps the
admin and the API available even when the apps cannot load or build; their pages then
answer a non-cacheable 503.

## Where an app answers

`app.zon` names the app and says where it is mounted, on the project's one domain:

```zig
.{
    .name = "www",                      // the app's id
    .label = "Website",                 // what the admin shows; the name when left out
    .plugins = .{ "newsletter" },       // whose content types it reaches; every plugin's when left out
    .mount = .{ .path = "/" },          // the root of the domain
    // .mount = .{ .path = "/newsletter" },   everything below /newsletter
    // .mount = .{ .subdomain = "app" },      app.example.com
    .tokens = .{
        .{ .name = "color-accent", .value = "#2f5d54" },
    },
    .fonts = .{
        .{ .family = "Inter", .url = "https://fonts.googleapis.com/css2?family=Inter" },
    },
}
```

`.plugins` names the plugins the app uses. Every read and call the app makes (its
templates, islands, frontmatter calls and middleware) reaches the project's own content
types and those plugins' types, never a type another plugin owns: a site that names
`.{ "newsletter" }` cannot list the shop's orders, whoever is signed in. Left out, the app
reaches every plugin's types. A name is `[a-z][a-z0-9_]*`, at most 64 of them; a plugin not
installed yet is no error.

`.name` is the app's id: what its records, its built pages (`www:/posts/hello`), its
build folder (`output/www/`) and the CLI know it by. The folder the app sits in is only
where it is read from, and may be renamed at will; two apps of one name fail the load.
Renaming the app itself is changing `.name`, and `publr project move_app --from www --to
site` hands its records to the new name.

A request goes to the app mounted on its subdomain, else to the path mount with the
longest prefix; with nothing there, `/` opens the admin and anything else is not found.
At most one app sits at the root; two apps in the same place, or a path under `/admin`,
`/api`, `/auth` or one starting with `_`, fail the build. The domain is the host of the
project's address (`--url`, `http://127.0.0.1:8080` by default); in development
`app.localhost:8080` reaches a subdomain app when the address is
`http://localhost:8080`.

Whoever runs the site can give an app an address of its own, away from its mount:
`addresses.zon` at the top of the apps folder lists them.

```zig
.{
    .{ .site = "https://kiosk.publr.app", .app = "pos", .url = "https://pos.mykiosk.com" },
}
```

`.site` is the site's own address (`--url`): a copy of the site elsewhere (an
environment, a clone) has another, so it never claims the entry. The app then answers on
that host alone, at the root (a path in `.url` is allowed), its links start there, and a
request its mount would have answered is sent to the address for good. Editing the file
rebuilds only the apps whose address changed; nothing in the database holds an address.
An app given two addresses, or two apps one host, refuses the file, and the apps loaded
before keep serving.

An entry with no `.app` moves the whole site: every app without an address of its own
answers under its `.url`, and its links, sitemaps and emails use that address, as do the
admin's links to the site, the address agents are given and the one `publr` commands
show. Its `--url` stays one of its own addresses while it runs: plugins' calls to it are
refused like calls to the new one.

```zig
.{
    .{ .site = "https://kiosk.publr.app", .url = "https://mykiosk.com" },
}
```

The site starts at `--url`; the file's address replaces it, and taking the entry out goes
back to `--url`. Only the host can change: the path stays the one requests arrive at, so
an address with another path refuses the file. Whoever moves the site writes the file and
runs `publr apps load` (a server also loads it once the apps folder holds still).

Inside an app everything is seen from its mount. Its routes, `content/` and its
middleware's `request.path()` start at `/` whether the app answers at the root, under
`/newsletter` or on `app.example.com`. What the engine writes follows the mount: an
island is fetched from `<mount>/_islands/<key>` and a generated asset from
`<mount>/_app/<file>`. A template never writes its mount: its own links start with
`Publr.build.base()` (`/newsletter`, empty at the root or on a subdomain), so
`${base}/issues` and `${base}/logo.svg` follow the app wherever it moves. Where a link
leaves the page's host (a canonical link, sharing, a sitemap, an email),
`Publr.build.baseUrl()` gives the app's full address. Both are build inputs: a new mount
or address rebuilds the app. `/_app/` holds only what Publr generates; a template naming
anything else there fails the build.

`.tokens` are the app's design tokens, layered over the stylesheet's defaults: every
`color-*` token is a utility family (`bg-canvas`, `text-ink`, `border-line`).

`.fonts` are the typefaces the app's pages load: a family and the `https://` stylesheet
that serves it. Every page links each one in its head, just before the app's own styles,
which Publr writes there inline; a font family is then used through a token
(`font-sans`). The admin's Design › Design system writes both lists
([`design save_system`](cli/design.md)), keeping the rest of `app.zon` as written, and
loads the apps so every page shows the change.

## Accounts and roles

A project has one set of accounts and one session for all its apps. With an app on a
subdomain, the session cookie is set for the whole domain, so one sign-in holds on every
app. What an account may do is its roles ([Auth](auth.md#roles)): an app's members hold
a role its plugin declares, whose grants reach the app's operations (`app.<feature>.*`)
and nothing of the admin's, so they can never enter the admin.

An app that names roles in `app.zon` sees a signed-in account holding none of them as
nobody: in its templates (`Publr.request.session`), its dynamic islands and its
middleware (`request.user()`).

```zig
.{
    .mount = .{ .subdomain = "app" },
    .roles = .{ "customer" },
}
```

A role named there that neither core nor a built-in plugin declares fails the build.

## Calling operations from a page

An app's pages call any operation its plugins made with `publr.operation.define`, at
`<mount>/_actions/app.<plugin>.<verb>` (`/_actions/app.cart.add` on the root app,
`/shop/_actions/app.cart.add` on one mounted at `/shop`). Credentials and the operation's
`.authorize` decide who gets through: one for untrusted callers (`.untrusted_callers`)
takes anyone it lets in; any other only someone signed in it lets in, where an
administrator is a signed-in person like any other (left out, `.authorize` lets in the roles
granted the operation). Core's own operations answer not found there, and a plugin the app
does not list in `.plugins` is denied. The call runs as the visitor, for the app, through
the same authorization, validation, transaction and logs as any other.

- **An island** posts JSON with the header `Publr-Request: 1` and reads the JSON answer.
- **A plain form** posts its fields, named as the operation's input; it is sent back with
  a `303` to its `redirect` field (a path on this site), or to the page it came from,
  with `?error=<name>` added when the call was refused.

```html
<form method="post" action="/_actions/app.cart.add">
  <input type="hidden" name="variant" value={variant._id}>
  <input type="hidden" name="redirect" value="/cart">
  <button>Add to cart</button>
</form>
```

**Files.** An operation whose input takes a file (`publr.Upload`) is called with
`enctype="multipart/form-data"`, its file input named as the field; an island sends the
same as `FormData` with `Publr-Request: 1`. A file of the wrong kind or too large is
refused beside its field; one larger than the operation takes in all is `413` before any of
it is read.

```html
<form method="post" action="/_actions/app.jobs.apply" enctype="multipart/form-data">
  <input name="name" required>
  <input type="file" name="cv" accept="application/pdf" required>
  <input type="hidden" name="redirect" value="/thanks">
  <button>Apply</button>
</form>
```

**Sealed records.** An operation whose input takes a record sealed end to end
(`publr.Sealed`) is called from a page that includes `/_app/vault.js`, its form naming the
record's fields under the input's. The script seals them in the browser, keeps the title in
clear, sends the rest as one sealed file and gives the visitor the key; they open what they
sent at `/_app/vault`. Sent without the script, the call is refused.

```html
<script src="/_app/vault.js" defer></script>
<form method="post" action="/_actions/app.jobs.write_letter">
  <input name="letter.name" required>
  <textarea name="letter.body"></textarea>
  <button>Send sealed</button>
</form>
```

**Other sites.** An operation for untrusted callers is the author's promise that anyone may
call it, so a page on another site may too (no other operation answers it): it asks first (the browser's `OPTIONS`,
answered with `Access-Control-Allow-Origin: *`) and posts JSON with `Publr-Request: 1`.
Such a call carries no cookies and runs as nobody signed in; its visitor is the one the page
names in the `Publr-Visitor` header (24 hex characters it makes and keeps), or none. Forms
from elsewhere are refused. Where a request seems to come from never adds trust.

A refused form comes back with the refusal's name, `?error=NotEnoughStock` when the
plugin refused in its own words, and the page says what it wants to about it:

```
const refused = Publr.request.param('error');
```

An island's JSON call gets the plugin's message too: `{ "error": "NotEnoughStock",
"message": "Only 2 left.", "problems": [] }`, and a refused input every problem beside its
field in `problems`.

## Visitors

Every visitor has a stable id, the `publr_visitor` cookie (HttpOnly, SameSite=Lax), set
by the first dynamic page, dynamic island or `_actions` call that finds none; a static page
never sets it, so built pages stay cacheable. Signed in or not, it stays the same.
Operations read it as the visitor (`ctx.visitor()` in a plugin): what a cart keys on, or
a segment a page shows. The activity log names an anonymous visitor `visitor:<id>`.

## Where a type lives

Every content type and taxonomy lives in one app (`"app": "warehouse"` in its
definition) or is Global (no app: a library every app may use). Its records live where
it does; no record carries an app of its own. A type is also shared, or not, with other
apps: a Global type with every app unless it lists some (`"shared": { "apps": ["www"] }`),
an app's type with none unless it says so (`{ "all": true }`, or the apps listed).
Either may change at any time; no record moves.

An app reaches the types living in it and the ones shared with it, and nothing else:
its templates, islands, frontmatter calls, middleware and `_actions` read, reference and
call on those types only, whoever is signed in. A warehouse that shares its stock type
with the website lets the website list stock levels; its suppliers, shared with no one,
stay in the warehouse. A reference field of an app's type offers that app's reach; one
of a Global type, the Global types.

Who may read a type is separate: Public (any visitor of an app it reaches reads its live
records) or Private (only people signed in, as their roles allow). The design's records
(templates, parts, patterns, moodboard cards) are the exception: each app has its own,
and `record list` narrows them with `app:is:<name>`.

## A template

A `.publr` file is JavaScript frontmatter over an HTML body with JSX constructs. The
frontmatter and every `{expression}` are JavaScript, and mean what the same JavaScript
means:

```astro
---
import Base from '../../layouts/base.publr';
import LatestPosts from '../../components/latest-posts.publr';
const post = Publr.build.getEntry();
---
<Base title={post.title}>
  <article>
    <h1>{post.title}</h1>
    <time>{post._createdAt.slice(0, 10)}</time>
  </article>
  <LatestPosts heading="More posts" island eager />
</Base>
```

Frontmatter supports synchronous JavaScript: functions, destructuring, arrays,
objects, `Math`, `Set`, loops, and seeded generators. TypeScript annotations are
stripped using the same parser as PJSX; no type checking runs during rendering.
Frontmatter and body expressions share one lexical scope:

```astro
---
const { seed = 7919 } = props;
let state = seed;
const random = () => ((state = (state * 16807) % 2147483647) - 1) / 2147483646;
const dots = Array.from({ length: 20 }, () => ({ x: random() * 100, y: random() * 100 }));
---
<svg viewBox="0 0 100 100">
  {dots.map(dot => <circle cx={dot.x} cy={dot.y} r="1" />)}
</svg>
```

Imports may name a `.publr` component or a relative `.js` / `.ts` helper. Helpers
use ES module imports and exports, including live bindings and reexports. Imports
stay inside the project's apps folder and participate in dependency tracking.
A helper reads through `Publr` as the template that calls it does: `Publr.build` in any,
`Publr.request` only where every template that calls it is `.dynamic`.
Named npm packages, Node APIs, filesystem access, network access, dynamic imports,
and asynchronous rendering are not available.

Every template is compiled to QuickJS-NG bytecode when the app loads; a template with no
frontmatter and no expression has nothing to run. Each page render gets a fresh
JavaScript context, which its components and module instances share, so nothing one page
leaves behind reaches another. Static pages save the resulting HTML/SVG, so serving them
runs no JavaScript and sends no client script; the interpreter's cost is paid when a page
is built or drawn per request.

What a template cannot do, and what to use instead:

| Not available | Instead |
|---|---|
| `async`, `await`, promises | every read answers at once |
| the network (`fetch`) | a plugin's operation: `Publr.request.call('<namespace>.<verb>')` |
| the filesystem, Node APIs, npm packages | relative `.js` and `.ts` helpers in the apps folder |
| `import()` | a static `import` |

When an app loads, Publr refuses what would fail every render: an unknown `Publr.*` read,
one only a request has on `Publr.build`, a redirect outside a page, and a `call()`, `userField()`, `header()` or `cookie()` name in the wrong shape. It
also renders each dynamic page and dynamic island once, for a visitor nobody knows, and
refuses the apps when one throws, the ones loaded before still serving. Anything else a
template gets wrong (a name never declared, a value read off `null`) fails where it runs:
a static page in its build, a dynamic one on the request that reaches it.

Zig writes the output: interpolated text and attributes are escaped, arrays flatten,
and computed `null`, `undefined`, and boolean children emit nothing. An address computed
into `href`, `src`, `action`, `formaction` or `poster` is often content: one that would run
as a script (`javascript:`, `vbscript:`) is written as `#`, on the server and in the
browser. `set:html` prints markup, always sanitized, and adds nothing to it. Kept: text,
headings, lists, links, images (`<picture>` too), `<video>` and `<audio>`, tables and inline
SVG drawings, with `class`, `id`, `role`, `aria-*`, `target`, `rel`, `loading` and the
attributes that describe them. Removed with everything inside: scripts, styles, frames,
embeds, `<template>`, `<noscript>`, `<select>`, `<textarea>`, `<math>`, `<head>`; and
`<link>`, `<meta>`, `<base>`. Removed, their text kept: forms and controls, `<canvas>` and
unknown tags. Removed from what is kept: `on…`, `style`, `name` and `data-*` attributes,
comments, and an address that is not `http(s)`, `mailto`, `tel`, `sms` or a path on the
site. In an SVG, references point only at its own parts (`#id`, `url(#id)`), its ids are
prefixed `svg-`, an animation never targets an address, a style or a handler, and `<style>`
or `style` never reach the page. Nothing skips it. A page that needs a script gets it from
the app's own files (`public/`, linked from a template), an island or an approved plugin
script, never from printed markup. `set:markdown` prints a string of Markdown (a text field
set to Markdown) as that markup: it is converted to HTML first, then sanitized the same way.
An element takes one of the two. A `<script>` with `set:json={value}` and no content of its
own holds the value as JSON, its `<`, `>` and `&` written as `\u003c`, `\u003e` and
`\u0026` so it can never close the script: a page's structured data,
`<script type="application/ld+json" set:json={{ "@type": "Product", name: product.title }} />`.
Any other script is written as authored, with no expressions filled in; an `{expression}`
in the opening tag of a `<script>` or `<style>` fails the build, since it would reach the
page as text. A literal `src="/app.js"` is put under the base path by itself. Components
receive `props`; children fill `<slot />`.
Data reads use the existing `Publr.build` / `Publr.request` context and permissions.
Request access requires a dynamic template, including when reached through an alias.
Time and randomness are JavaScript's. "Now" (`Date.now()`, `new Date()`) is the time the
page is drawn: when the app was built, for a page built ahead, and the request's time for a
dynamic one. `Math.random()` is random when the page is drawn: per request on a dynamic
page, but on one built ahead a new draw on every build, so the page is rewritten and its
cache purged each time and a static island's placeholder will not match it. `publr apps
load` names each such use under `warning:`; when it is meant, say so on the line before,
`// publr: random on purpose`, and the warning goes. A seeded generator gives a pattern
that stays the same from build to build.
`Publr.build.managed()` is true where someone else runs the site and keeps its Publr up to
date (Publr Cloud), false where it runs on its own: the starter shows "Dashboard" on one and
"Deploy now" on the other. Pages are built where the site runs, so a site moved to Cloud
reads true there.

The engine bounds its heap to 32 MiB and stack to 512 KiB, interrupts runaway
execution, and limits each computed output block to 8 MiB and 64 nested levels.
Errors retain the template or helper filename. Keep PJSX components and island
directives in the outer template markup; computed JSX may embed static `.publr`
components. JSX-bearing helper modules are not supported; put JSX in `.publr` files.

## Settings an app reads

An app's own settings (its name, phone, footer text, its home page's headline and cards) are
a settings set: one set of values, edited in the admin under Settings, live once saved.
`publr settings define --definition '{"name":"home","label":"Home","fields":[...]}'` makes
one (fields as a content type's), or the app's plugin defines it from its code;
`publr settings save --name home --values '{"headline":"..."}'` writes its values. A
template reads it with `Publr.build.settings('home')` (`Publr.request.settings` on a
dynamic page):

```astro
---
const home = Publr.build.settings('home');
const cards = home.products ?? [];
---
<h1>{home.hero_title}</h1>
<ul>{cards.map((card) => (<li>{card.title}</li>))}</ul>
```

It is an object of the set's fields, a field never saved left out. A repeater field
(`home.products`) is its rows, each a plain object of the row's fields (`card.title`), as
`query` answers them. Saving the set builds the pages that read it again. `getEntry` and
`getCollection` refuse a settings set.

## The Publr API

| Static, `Publr.build.*` | Dynamic, `Publr.request.*` |
|---|---|
| `getEntry()`: the live record this `[slug]` page is for; `getEntry({ type: 'post' })` another type at this slug, or, off a `[slug]` route, the type's one record; `getEntry({ type: 'page', slug: 'home' })` one record by slug; on a `[slug]` page `where: 'layout != "home"'` leaves records out of the route | `session`: who is signed in (`.email`, or null) |
| | `visitor`: the id Publr keeps for this visitor in a cookie, signed in or not: the one operations see as `ctx.caller().visitor` (a cart is kept by it); empty in a dynamic island's prerender |
| `getCollection({ type, limit, offset })`: live records, newest first | `header('name')`, `cookie('name')` |
| `getReferences(entry, 'field')`: the live records a reference field points at, in the order stored; `getReference(entry, 'field')` the first, blank when none | |
| `locale()`: the language the page is in (`pl`, the main one's own code), empty on a site without languages: `<html lang={locale}>`; `languages()`: the page in every language, `{ code, label, href, current, main }`, for a switch | |
| `get('order', id)`: the live record by id, null when there is none or it is of another type; `findOne('product', 'sku', 'EG-50')` the one whose field holds the value; `find('variant', { product: id }, { limit, offset })` live records, newest first, filtered on at most one field by equality | `param('error')`: a value from the address's query string, null when absent |
| `query('*[_type == "variant" && product == $id] \| order(price.GBP) { _id, title, price }', { id: product._id })`: a [GROQ query](queries.md) over what the visitor may read, its answer plain JSON in the same shape every read gives a record; a static page that queries rebuilds when any record changes | `query(...)`: the same, per request |
| | `call('inventory.levels', { product: id })` (or `app.inventory.levels`): a read a plugin made with `publr.operation.define`, with its input, as the visitor; the answer is `.data`, plain JSON |
| `media(entry.photo)`: the file a media field holds, `{ url, alt, title, width, height, key, mime_type }`, null when there is none the visitor may see (a private one, to a visitor); `mediaUrl(entry.photo, { w, h, fit: 'cover', q })` its address, resized, empty when none; both start where the site's media is served (`/media/…`, or the address a plugin gives through the mod `media.base`) | `media(...)`, `mediaUrl(...)`: the same, per request |
| `money(entry.price)`: a money field in the site's default currency as the site writes it (`£9.25`), else in the field's first; `money(entry.price, 'EUR')` in that one; empty when the field holds none | `money(...)`: the same, per request |
| `date(post.publishedAt, { zone, format })`: a moment (ms, a `Date` or an ISO text) on a zone's clock, summer time included: the site's zone (`project set_time_zone`, UTC until one is chosen) unless `zone` names one (`'Europe/Warsaw'`); `format` defaults to `YYYY-MM-DD HH:mm`, see [Dates](#dates) | `date(...)`: the same, per request |
| | `getCollection(...)`, `getReferences(...)`: records, read per request |
| | `userField('<group>.<field>')`: a custom field of the signed-in user, as text; null when signed out or empty |
| | `call('<namespace>.<verb>')`: runs an operation that allows frontmatter calls, as the visitor; its answer is `{ state, data, error }`, `data` what it returned |
| | `redirect(path)`: a page answers `303 See Other` to `path` instead of rendering; an empty path renders the page |

A page redirects from its frontmatter, with any string expression over what it read
before, and does it under a condition:

```astro
---
const session = Publr.request.session;
if (!session) {
  Publr.request.redirect('/login');
}
---
```

The path must be on this domain (`/…`, never `//…` or another host). Only a page redirects,
never a layout, a component or a build. The frontmatter is plain JavaScript: a redirect or
a call goes under any condition, and `!`, `&&` and `||` give what they give in JavaScript
(`{count || "none"}` writes the count). A value that may be null is read with `?.`:
`session?.email ?? ""`.

A page can also run a read when it is opened, `Publr.request.call('identity.providers')`;
name it (`const offered = Publr.request.call(…)`) to read what it returns: `offered.state`
(`answered`, `failed`, or `pending` for a plugin's job still on its way), `offered.data`,
and `offered.error` when it failed ([Islands that wait](#islands-that-wait)). It runs as the visitor, through the same pipeline and policies as the API,
so a page can read nothing its visitor could not. A write fails the render: a page's GET
has no CSRF check and a link from anywhere opens it, so a page view counted or onboarding
marked seen is an island or a form. A prefetch (`Sec-Purpose: prefetch`) runs nothing:
opening the page is the event. A call that is refused or fails reads `failed` with empty
`data`, and the page renders; one placed after a redirect never runs for a visitor sent away.

Records come through the same `record.list` and `record.get` operations the
API offers, and a template only ever sees live records. Who reads them depends
on who the render is for. Anything shared by every visitor (a built page, a
static island, a prerender) reads as an anonymous caller: live records of
public types and nothing else. A render made for one request (a dynamic page, a
dynamic island) reads as the signed-in visitor, within that user's roles and
the plugins' policies; a visitor whose roles grant no record reads (an app's
member) reads what anyone may, live records of public types. What is private to
a member (their orders, their projects) a page reads through its feature's own
operation, `Publr.request.call('app.<feature>.<verb>')`, which decides what the
visitor may see. A record reads as a query answers it: its fields (`post.title`,
`post.body`, text or null), then `_id`, `_type` (the handle), `_createdAt` and `_updatedAt`
(`2026-09-03T14:05:09.123Z`), and on a term under another its `parent`. A reference field is followed with `getReferences(post,
'sections')`: a collection of the records it points at, in the order stored. A target
not published yet is left out. One the reader may not read stays in its place as a
restricted one: `_restricted` true, `_type` its type, `_reason` why (`access`: a Private
type or roles that do not reach it; `not_shared`: its type is not shared with this app;
`deleted`: in the trash or gone for good), `_message` what to show, and no `_id` or field. The page decides
what to draw: skip it, or say "Teachers only". `getReference(post, 'seo')` is the first
of them, blank (empty `_id` and `_type`, no fields) when the field points at nothing, so
`seo.description ?? ""` reads either way.
Every target is a dependency of the page, so its arrival or change rebuilds it,
and a render reads each record once however many fields point at it.

A money field is written with `money(product.price)`: the amount in the site's
default currency, with the symbol, format and separators the site set for it
(`money.currencies`), `£1,234.56` or `1 234,56 €`; a field without that currency is
written in its first one, as `money text` writes an amount. A second argument names
another of the site's currencies. What no plugin describes, and every currency while no
plugin names the site's currencies, is written exactly as CLDR (and browsers'
`Intl.NumberFormat`) writes money in the page's language, else the site's main language:
its symbol, separators, grouping, minus sign and where the symbol goes. `¥12,000`, `€6.50`,
`PLN 29.00` and `-$6.50` on an English page; `6,50 €`, `29,00 zł`, `1234,56 zł` and
`12 345,67 zł` on a Polish one (a local sign only in its own language, the code elsewhere;
Polish groups digits only from five). A page that writes money depends on the currencies,
so changing them rebuilds it.

On an HTML page the amount carries its value and currency, so a script reads the amount
without reading its text back: `<data value="12.40" data-currency="PLN">12,40 zł</data>`.
Inside `<title>`, `<textarea>` and `<option>`, in an attribute, in a string built from it
and in JSON it is the text alone.

A page that follows a tree of references costs one `record.get` per record it
reaches, and each of those is tens of kilobytes of arena: a page reaching five
hundred records needs more memory than a live request has. Such an app is
built (`publr build`, `serve`, or on its first visit) and its pages served as files; the
shared chrome (a header and footer read from the app's settings) is a static
island, built once. Drawing the same page per request (a `.dynamic` page, or one read
per visitor) fails with an out-of-memory response.
The type of `getEntry()` and of a bare `getCollection()` comes from the
template's place in `content/` (`posts/[slug].publr` reads `post`); a
component names it (`{ type: 'post' }`). A type the project
does not have yet (a fresh install, or one that is not public) is an empty
collection, and its entries are not found: the app builds before the content
exists, and the type's arrival rebuilds what read it.

**A template that reads `Publr.request` is dynamic; one that reads only
`Publr.build` is static.** Nothing is declared. A dynamic template's name
must say so, `<name>.dynamic.publr`, or the build refuses it naming the
rename; the `.dynamic` never appears in a route. A template may carry the
marker without reading the request, to be rendered per request anyway.

### Dates

A template has no `Intl`, so `toLocaleString` cannot write a time in a zone.
`date(moment, { zone, format })` does: `date(post.publishedAt)` is `2026-12-10 14:05` on
the site's clock, `date(hour.time, { format: 'HH:mm' })` an hourly forecast's hour, and
`date(at, { zone: 'America/New_York', format: 'ddd D MMM, h:mm A' })` is
`Thu 10 Dec, 8:05 AM`. A page that writes a moment on the site's clock depends on the
site's zone, so changing it rebuilds the page.

| Token | Writes | Token | Writes |
|---|---|---|---|
| `YYYY`, `YY` | `2026`, `26` | `HH`, `H` | `09`, `9` (0 to 23) |
| `MMMM`, `MMM` | `December`, `Dec` | `hh`, `h` | `09`, `9` (1 to 12) |
| `MM`, `M` | `03`, `3` | `mm`, `ss` | `05` |
| `DD`, `D` | `07`, `7` | `A`, `a` | `PM`, `pm` |
| `dddd`, `ddd` | `Thursday`, `Thu` | `Z` | `+01:00` |

Text in `[brackets]` is written as it is (`[at] HH:mm`), and so is every character that
starts no token. Month and weekday names are in the page's language, translated like its
other words under the contexts `month`, `month short`, `weekday` and `weekday short`
(`msgctxt "month"`, `msgid "January"`); English where there is no translation. A zone
keeps the rule it follows today, so a moment years back may read an hour off where that
rule changed since.

## Templates, parts and patterns

A route's file may hand part of its page to the block editor. The element marked
`data-publr-template` is the route's template; inside it, elements marked
`data-publr-slot="title"` and `data-publr-slot="content"` are where each page puts its
record. An element marked `data-publr-template-part="header"`, in any file, layouts too, is
a template part every page placing it shares.

```html
<main data-publr-template>
  <h1 data-publr-slot="title">{post.title}</h1>
  <div data-publr-slot="content" set:html={post.body ?? ""}></div>
</main>
```

The file is the default. Editing the template or a part in the block editor saves an
override, a published record of the app (`template` by route, `template_part` by name, see
[Content](content.md)). After the file renders a page, the route's override replaces the
inside of its `data-publr-template` element, each slot of the override filled with what the
file rendered into the slot of the same name, and each part's override replaces the inside
of every element placing it. An override is admin-authored markup, so it passes the same
sanitizer as `set:html` first; what the file renders into a slot is the app's own and is
kept as it is. A page without the markers, or with no published override for them, is
exactly what the file renders. Static pages are built the same way, and publishing or
resetting an override rebuilds the pages that place it.

The app's stylesheet is made from its templates, so it has no rules for the classes the
block editor writes into a record or an override (`text-7xl`, `bg-[#0c0f0d]`). Each page
carries those itself: the classes its markup names that the stylesheet does not style are
compiled with the app's tokens into a `<style>` at the end of its head. The root paths that
markup holds (a block's `/media/…` image, a link to `/about`) go under the path the project
is served at, as a template's own do.

The block editor draws a record inside its route's template and the page around it, as the
file renders them for a published record of the type. With none published, the file renders
for the record being edited, its unpublished copy, or for a new one: an empty title and the
type's defaults. A template should read its record with fallbacks (`post.body ?? ""`)
so it renders for an empty one.

Patterns are starting points the editor copies into a page; editing a placed copy changes
only that page. The defaults are files, `design/patterns/<name>.html`, each a `---`
header (`label:`, `category:`, `description:`) and then the fragment, at least two of the
editor's blocks in its block markup (`data-pb-block`, as the editor saves them: build one in
the editor and publish it to the library to get the markup). Markup that is not a block is
refused, so the library only offers what the editor can edit. A `pattern` record of the
same name replaces one, of a new name adds one.

A pattern published from the editor may carry variants: complete alternative
compositions, two or more, one of them the default a fresh copy starts from. It may also
name the color context a fresh copy wears (one of the design system's contexts) and the
contexts its copies may not wear. The record keeps them as fields of its own; a file
pattern has none until it is published from the editor.

The admin's Design area lists them: Templates (every route whose file marks a region and
every part a file places, Default or Overridden, with Reset) and Patterns (File,
Overridden with Reset, or Added with Remove). Reset and Remove move the record to the
trash.

## Markdown pages

A `.md` file under `content/` is a page, routed by its name like a `.publr` one:
`content/guide/install.md` answers at `/guide/install`, `content/404.md` is the not-found
page. Its frontmatter is `key: value` lines; `layout` names the `.publr` layout by its
relative path, every other key reaches the layout as a prop, and the page's HTML fills the
layout's `<slot />`:

```md
---
layout: ../../layouts/base.publr
title: Installing
---
# Installing

Download the binary, then run `publr new`.
```

Without `layout` the page is the HTML alone. A value is plain or in quotes; lists and
nesting are refused. As with any component call, a key the layout never reads is refused,
naming it. The page is static, rebuilt when the file or its layout changes.
`[slug].md`, `[...path].md` and `.dynamic.md` are refused: a file has no record to fill.

The Markdown is CommonMark's common core with GitHub's tables and strikethrough:
`#` headings, paragraphs, rules, fenced code (its language becomes
`class="language-<word>"`), quotes, nested lists, tables, emphasis, code, links, images,
autolinks and hard breaks. Setext headings, indented code, reference links, footnotes and
task lists read as text. HTML in the file is the app's own markup, kept as written and not
sanitized; a capitalised tag is a component, which a Markdown page cannot import. Braces
are text, never expressions. The same converter serves `set:markdown`.

Words a site's owner edits belong in records; a Markdown page suits writing kept with the
code, such as docs or a changelog.

## Pages, components, islands

| | HTML is made | reaches the visitor |
|---|---|---|
| static page (`name.publr`) | at build, to a file | the file |
| on-demand page (`name.isr.publr`) | on its first visit, to a file | the file, from the second visit |
| dynamic page (`name.dynamic.publr`) | per request | the response, rendered now |
| static island | at build, to a file | fetched by the page on every view, kept 60 s |
| dynamic island | per request | fetched by the page on every view, never kept |

`<X />` embeds a component into the page at the page's time. `<X island />`
makes a static component a fragment of its own, built once per distinct set
of literal props to `output/<app>/_islands/<key>.html` and shared by every page
that names it. `<X dynamic />` places a dynamic component as a fragment
rendered per request; a dynamic component is always placed with `dynamic`
(embedding it in a static page is refused), and on a dynamic page it is
rendered straight into the response. Islands nest without limit.

A page named `.isr.publr` (incremental static regeneration) is built on its first visit
instead of with the site's build: `content/blog/[slug].isr.publr` keeps a blog of thousands
of posts out of the build, and each post is a file from the moment someone opens it. It
records what it read like any built page; when one of those changes, its file is dropped,
and the next visit builds it again. `publr serve` builds every other page ahead of time,
and after a change treats it the same way: the pages the change reached are dropped and
built again on their next visit, so one click on a site of thousands of pages builds only
the pages people open. Under `--dev` every page that is not dynamic is built on its first
visit (see [Building and serving](#building-and-serving)), so a big site starts at once
while you work.

Until the fragment arrives, an island's placeholder is the build's own render of it, its
prerender: a dynamic island drawn for a visitor nobody knows, a static one the copy built
last, which the page is not subscribed to. So the page is drawn with the island in place at
about its size, and little moves when the real one swaps in. Children instead are a
placeholder of your own (`<Cart dynamic><CartSkeleton /></Cart>`), and `prerender={false}`
leaves it empty: for an island too large to repeat in every page, too costly to draw at
build, or whose anonymous copy would mislead for a moment ("Your cart is empty" to someone
with items). A bare `prerender` is refused: it is the default. `eager`
fetches at once; without it a fragment is fetched when it comes within a
viewport of the fold. `cache="<seconds>"` sets how long a visitor keeps the
fragment (60 for a static island, 0 for a dynamic one); two call sites naming
the same fragment must agree.

### Dynamic only for some visitors: `dynamic-if`

A dynamic island is a request to the server on every view. When most visitors would get
the same answer (a greeting that only a signed-in visitor sees differently), the browser
can decide whether to ask at all:

```astro
<SignedIn dynamic-if="signedIn" />
<Cart dynamic-if="hasCart" />

<script>
  Publr.islands.condition('hasCart', () => document.cookie.includes('cart='));
</script>
```

`dynamic-if="<name>"` places a dynamic island that is fetched only if the browser's
condition of that name holds, decided on each view once every script on the page has run.
When it is fetched, it is a dynamic island like any other: rendered per request, the
server checking everything; the condition only decides whether to ask. Otherwise the
visitor sees what any island shows before it arrives: its prerender, or
its children, or nothing under `prerender={false}`. A page names its conditions with
`Publr.islands.condition(name, fn)`, plain JavaScript returning true or false. `signedIn`
is already there: Publr's own hint (`publr_signed_in`), set with the session at sign-in,
cleared at sign-out, and set again by the server whenever a valid session arrives without
it. A condition that is not there, or throws, fetches the island anyway, with a warning in
the console: a mistake costs a request, never the wrong content. The name is a letter,
then letters, digits or `_`; `dynamic` and `dynamic-if` on one placement is a build error,
and so is `dynamic-if={…}` (braces always mean the build or the server). A conditional
island is never preloaded.

### Drawn again when what it shows changes: `live`

A dynamic island can be drawn again the moment what it read changes, with no reload and no
script of the page's own: "Waiting for payment…" turns to "Paid" once the payment lands, a
kitchen screen shows the new order.

```astro
<PaymentStatus dynamic live />
```

The fragment says what it read and as of which change. The page keeps one WebSocket to
`<mount>/_live` while it shows a `live` island and tells the server what that island read;
the server tells the page the moment any of it changes, whoever changed it (a visitor, the
admin, a webhook, a job), and the page fetches the island again as the visitor, the server
checking everything as on the first fetch. What it showed stays until the new one arrives.
Nothing is asked on a timer; a page without a `live` island opens no socket. What the island
read includes what the plugin operations it calls read
(`Publr.request.call('app.orders.status')`), compiled in or installed: an order turning paid
redraws it.

A static island can be `live` too (`<LatestPosts island live />`): the page watches its
built file over the same socket, and fetches it again the moment the server builds it again
after a change, so an open page shows the new list without a reload.

### Drawing islands again from the page

Code on the page draws islands again when it knows they are out of date:

```js
// After the page's own change, or in an effect when a prop it shows changed.
Publr.islands.refresh('cart');          // every island of that component on the page
Publr.islands.refresh(button);          // the island an element sits in
```

The island is fetched again past every cache, its own `cache` included; what it showed stays
until the new one arrives. A script may call it before the island loader has arrived (it loads after
the page): the call is held, and answered once it has.

`Publr.call` runs one of the app's operations as the visitor, the way a form does, and
draws again each dynamic island on the page that read what the call changed:

```js
const cart = await Publr.call('cart.add', { variant: id, quantity: 1 });
```

The answer comes back as the operation gave it; a refusal throws an error carrying the
plugin's `error`, `message` and `problems`. The server says which change keys the write
touched (`Publr-Changed`), and the islands that read one are fetched again: the cart badge,
the mini cart and the cart page's totals, whichever the page holds, with no island named.
While the page's calls are on their way, every redraw they cause, and every one the server
pushes to a `live` island meanwhile, waits; once the last call settles, each island is
drawn again once. So the page shows the result at once (the line, the count and the total
as the server will make them, not a "loading" line: the operation's guess, below), and the
server's view replaces it only when it includes every call, matching what was shown.

### Guesses

A guess paints what one operation will change, the moment `Publr.call` starts and before the
request is sent, so the page answers a click on a slow connection too. The plugin that owns
the operation ships it, in its site script; the site writes none. A site gets a plugin's
guesses by building its islands from the plugin's blocks, or from its own markup carrying the
plugin's hooks: attributes `data-<plugin>-<name>` (`data-orders-line`, `data-orders-count`).
The hooks say what an element is, never how it looks: the classes, the markup and the look
stay the site's.

```html
<ul data-orders-lines class="cart">
  <li data-orders-line="tea-1">Sencha × <span data-orders-quantity>2</span>
    <data data-orders-amount value="24.80" data-currency="PLN">24,80 zł</data></li>
</ul>
<!-- a line not in the cart yet, cloned by the guess -->
<template data-orders-new-line><li data-orders-line>…</li></template>
```

A plugin registers one guess per operation, named as `Publr.call` names it:

```js
Publr.guess('orders.add', (input, page) => {
  const line = page.all('line').find((one) => page.hook(one, 'line') === input.item)
    ?? page.clone('new-line', page.one('lines'));
  const quantity = page.one('quantity', line);
  page.text(quantity, String(Number(quantity.textContent) + input.quantity));
  // …the amount, the count and the subtotal the same way
});
```

`page` sees and writes only elements with the plugin's own hooks: `all(name, within?)`,
`one(name, within?)`, `closest(element, name)` and `hook(element, name)` find and read them;
`text(element, text)` writes the text of one that holds no elements; `attr(element, name,
value)` writes `hidden`, `value`, `checked`, `selected`, `disabled`, `min`, `max`, `title`,
`datetime`, `aria-*` and the plugin's own `data-<plugin>-*` (`null` removes one), and on a
hooked `<img>` or `<source>` also `src`, `srcset`, `sizes` and `alt`, so a new line can show a
picture the page already loaded (a product card's);
`amount(element)` reads the `{ value, currency }` of the amount it is or holds;
`setAmount(element, value)` and `format(value, currency)` write an amount the way the page
already writes that currency, learnt from an amount on the page; `clone(name, into,
before?)` puts a copy of the site's own `<template data-<plugin>-<name>>` into a hooked
element; a guess puts the copy where the server's view will have it (a new cart line last), and
the site keeps its template outside the list or first in it, so a rule on the last child (a
divider between lines) reads the guess and the server's view alike. Anything else (a class, a
style, markup of its own) is refused, and the call goes on
unguessed. Any lookup may find nothing: a page shows only the parts of the cart it wants.

Everything a guess writes through `page` is taken back by itself; the function may also
return an `undo` for anything else. A refused call is taken back, and the guesses of calls
made after it are painted again on what is left, so three quick clicks with the second
refused show the first and the third. An island that arrives while calls are on their way
gets their guesses painted on it again. Once every call settled, the islands that read what
the calls changed are drawn again and the server's view replaces every guess on them; a
guess on an element outside such an island stays, so keep hooked elements inside the islands
that read the plugin's records. A guess only paints: prices, stock and totals are the
server's, and the guess reads what it needs from the page.

A guess registered again replaces the first (`Publr.guess(name, null)` removes it), so a site
replaces a plugin's guess by registering its own once the page has loaded
(`DOMContentLoaded`). Registered before the island loader arrived, a guess is kept and used.

### Islands that wait

A dynamic island can show what another server answers (live shipping rates, a search
through an outside service, fields kept in another system) without anything waiting on
that server: the plugin answers through a job that returns a value (see
[Results](plugin-api.md#results)), and
the island calls it like any operation.

```astro
---
const rates = Publr.request.call('courier.rates', { cart: cart.id });
const stock = Publr.request.call('supplier.stock', { sku: product.sku });
---
{rates.state === 'pending' && <p>Getting rates…</p>}
{rates.state === 'answered' && <RatesList rates={rates.data.options} />}
{rates.state === 'failed' && <p>Rates are not available: {rates.error}</p>}
{stock.state === 'answered' && <p>{stock.data.count} in stock</p>}
```

`call` always reads `{ state, data, error }`. An operation answers at once: `answered`, or
`failed` with its words. A job answers later: the first draw queues it for this visitor and
reads `pending`; the island is watched over `/_live` and drawn again when it comes, reading
`answered` (its answer as `data`) or `failed` (`error` says why: its own words, or
"Timed out" past its time). Each call is its own part: an island over ten sources shows each
as it answers, never waiting for the slowest. Answers are kept a short while, a minute past
the job's time: the island drawn again, or the page reloaded, reads them without asking
again; a hard refresh asks again.

An island's prerender (its copy built into the page) asks for nobody: a job's `call` reads
`pending` there, so the page is drawn with the island waiting, the same size as when it
arrives, and the rows fill in without moving anything below.

Only a dynamic island waits: in a dynamic page, a job's `call` reads `failed` (put the part
in a component placed with `dynamic`), and built pages and static islands never call.
Everything an island prints is escaped like any other value, the answer and its `error`
included; `set:html` sanitizes it.

A page carries its stylesheet inline, preloads the static islands it will
place (nested ones included), and links the island loader and, when it will
hold an interactive component, the app's client stores, each as its own
low-priority module script.

Plugins that provide `site.output` add to every page with a `<head>` and a `<body>`,
without the app naming them: their meta tags, links and structured data where the app
closes `</head>`, their markup where it closes `</body>` (an SEO plugin's Open Graph tags,
say). Turning the plugin off takes them away when the pages build again. See [What a plugin
adds to every page](plugins.md#what-a-plugin-adds-to-every-page).

Templates are written with Tailwind classes; the page carries short names, one per
declaration. When the app loads, every declaration of the classes its templates and
interactive components name gets one, a class is written as its declarations' names, and
the stylesheet holds each declaration once. The stores import the same names
(`_app/class-book.js`). The classes found are those in `class` attributes, in a component's
props written as plain attributes named `classes` or ending in `_class` or `_classes`
(`<CartLines line_classes="grid gap-3" />`), and every whole class in the quoted strings of
templates and helper modules, as Tailwind finds them: a class
a value picks (`class={done ? 'bg-lime-500' : tone}`, `tone` from a helper) is styled on
every page and island; one built from pieces (`` `bg-${color}-500` ``) is not. A class the
stylesheet does not make is written as it is, and so is a class the app's own `style.css`
selects (`.grid`), even when a utility has its name: the utility still applies under that
name, beneath `style.css`, and the app's rule wins where both set a property.
In an interactive component a class is never built from a value
(`pl-${n}`): the build fails and says to pick whole classes from a set or to pass the
value as a CSS variable in `style`.

## Interactive components

Interactivity is a client concern and says nothing about when a component
renders. An app's `interactive/*.ptsx` are PJSX components, compiled by the
same toolchain as the admin: the server renders them with PublrJS wire
attributes, the client half lands in `<mount>/_app/stores.js`, and a `.publr`
component wraps the call site (`<Disclosure label={props.label} />`) so the
app still decides whether it is embedded or an island.

An app compiled into Publr has them lowered to Zig. An app read from the project's folder
has them built before it loads: `publr apps load` and `publr serve` run the lowering the
binary carries (its SDK's `pjsx_gen`, its own process: Publr links no compiler) for every
app whose `interactive/` changed, into the app's `.interactive/`, and the server draws them
from there, their render as JavaScript in its script engine, the same markup. A change
the running server sees before `apps load` built it is refused, saying so, and what loaded
before keeps serving. A plugin's interactive components are placed the same way
(`plugin:<plugin>/<Name>.ptsx`; see the plugin guide). A call site hands such a component a
list or an object the page's script made (`addresses={account.addresses}`) as well as text.

## The toolbar

Every page links `<mount>/_app/toolbar.js`. For someone signed in who may use the admin, it
shows a small bar with a link to the admin and, on a page that renders one record (a
route whose `Publr.build.getEntry()` reads it, by slug or as its type's one record), a
link to that record's editor named by its type ("Edit Post"). It wears the admin rail's
colours and mark, whatever the app looks like. An app's member, whose roles reach none of
the admin's operations, never sees it. The bar can be dragged by the mark, and the browser remembers where.
Hiding it is remembered too; a small triangle then appears when the pointer reaches the
page's bottom-right corner, and clicking it brings the bar back.

While the bar shows, a paste with nothing focused (what a dictation app does when it stops
listening) shows the words above it with **Ask in admin**: the admin's Build page opens in a
new tab with them in the prompt and the page's address sent with them, for the person to
send with Build. The page never starts a turn: its scripts are its author's. Pictures are
not carried; the bar says to paste them in the admin. Esc or the X dismisses the words.

Anonymous visitors pay for one cookie read. Signing in sets a readable `publr_signed_in=1`
beside the HttpOnly session cookie, and signing out clears both. Without that cookie the
script stops and PublrJS is never fetched. With it, `GET /_publr/toolbar?path=<page>`
answers `{ signed_in, name, admin, edit, edit_label }` as the session sees it. If the
session has ended, the script clears the cookie.

A page's scripts are its author's, so they never run as someone who may use the admin. The
admin always has an origin of its own (`serve --admin-url`; by default `admin.<host>` on the
site's port, `admin.shop.localhost` for a site at `shop.localhost`), so the site's host never sees the
admin's session: a signed-in administrator gets the page as it is, its storage, cookies and
other sites' embeds working. The admin's host sends any page opened there to the site's
host, through `/_publr/staff`, which keeps a pass there for 12 hours. The first admin page
after a sign-in goes the same way and comes straight back, and so does one every 6 hours the
admin is used, so the toolbar shows however the site is opened; signing out of the admin
gives the pass up. The pass shows the
toolbar (its links to the admin's host) and opens nothing else. The site's host sends
`/admin` and `/auth/sign-on` to the admin's.

A browser that holds more cookies for the host than a request can carry (other sites' own,
left from when several shared the host) is not turned away with a 431: the answer expires
every cookie of another Publr it can see (`publr_…_<mark>` whose mark is not this site's)
and sends the browser back to the same address, which then fits. The site's own cookies stay,
and its session with them. Cookies a branch sets are kept under its path and for a week at
most.

On the admin's host, a page loaded in a frame (a preview, the editor's canvas) is sandboxed
without `allow-same-origin`: its origin is opaque, the session cookie is not sent from it,
and `localStorage` and `document.cookie` throw. Everything it sends is a visitor's request,
never the administrator's: the session is taken out and the frame's own visitor put in,
derived from the session, so islands, `_actions` calls and forms work there as for anyone. A
guard script, first in its head, puts a notice ("Hidden while you're signed in") inside
every frame of another site, which would inherit the sandbox. The toolbar shows in no frame
the admin made; a page on the site's own origin that frames it (a site embedding Publr for
the browser) gets the bar inside. Publr in the browser keeps its cookies in its worker, so
there every page it answers asks whether to show the bar.

Tools from outside the page join the bar instead of drawing their own: the Publr
extension's select, comment and send show after the edit link. A child of
`<publr-toolbar>` with `slot="tools"` goes there; the window gets a `publr:toolbar` event
once the bar is up. The bar moves and hides with its tools.

An app that should never show it, even to administrators, opts out in its `<head>`:

```html
<meta name="publr-toolbar" content="off" />
```

## Middleware

An app's `middleware.zig` sees every request for the app before anything else does,
whatever its method: pages, not-found pages, islands. It answers the request or lets it
through. `/admin`, `/api`, `/auth` and the app's assets (`/_app/`) never reach it. The
addresses tools sign in through (`/oauth/…`, `/.well-known/oauth-…`, `/mcp`) reach it
first, so an app may answer them itself, with its middleware or a page at that exact path;
otherwise the site's own sign-in for tools answers them.

```zig
const std = @import("std");
const publr = @import("publr");

pub fn middleware(request: *publr.Request) !?publr.Response {
    if (!request.starts_with("/members")) return null;
    if (request.user() == null) return request.redirect("/login");
    return null;
}
```

`null` lets the request through; a `publr.Response` is the answer, sent
`Cache-Control: private, no-store`. The request gives `method()`, `path()` (inside the
app, as its routes see it), `base()` (what the app's URLs start with, `/newsletter` or
nothing), `query(name)`, `header(name)`, `cookie(name)`, `host()`, `user()`, the signed-in
visitor (with its `roles`) or null, and `user_field('<group>.<field>')`, as `userField` in a
template. `call(Operation, in)` runs any operation as the visitor,
through the same pipeline and policies as the API. `posted()` is the request's body, and
`io()` what a call elsewhere (`std.http.Client`) runs on, while the request waits.
`print()` formats text that lives as long as the request. The answers are
`redirect(url)` (a `303` to a path on the domain or any URL), `respond(status, html)` and
`json(value)`; a `publr.Response` built by hand may also set `content_type` and up to
eight `headers` of its own (`WWW-Authenticate`, `Link`).

The file is Zig, compiled into the binary with the app: it imports `publr` and every
built-in plugin by its name (`@import("<name>")`). An app without one builds as before,
and nothing runs. An app built to files and served elsewhere (`publr build` to a CDN) has
no middleware.

## Delivery gates

Plugins decide who sees the apps. A built-in plugin declares a gate with
`host.delivery_gate` (a `publr.Host.Gate`), and before a page, a not-found page or an island goes out, each is
asked about it with the system's context, the visitor and the path; `delivery.header(name)`
and `delivery.cookie(name)` read what the request carries, so a gate can open the site to
someone who holds a pass without being signed in: a share link's token kept as a cookie or
sent as a header, a paywall's ticket. A gate stays silent
(`.open`), lets it through for this visitor only (`.private`: sent
`Cache-Control: private, no-store`, never from a built file a shared cache might hold), or
answers in the page's place (`.refuse`, a 4xx or 5xx status and a page). The first refusal
wins; a gate that fails ends the request. The apps' assets are never gated. A paywall, a
members-only area and Publr Cloud's preview mode are all gates in plugins; the core has
none of its own. Built files are gated like renders: the gates are asked first, whatever
answers the request.

## Pages in other languages

On a site with languages (the languages plugin), each language other than the main one has
its pages under its address: `/pl/products/kubek` is the app's `/products/:slug` page read
in Polish, the record found by its Polish slug (or its main one where it has none). One
template serves every language. Every root path the page writes keeps the address (`/pl`),
its islands too, except the library's files: `/media/…` is one address in every language,
whether it comes from `media()`, `mediaUrl()` or a richtext body. The head gets
`<link rel="alternate" hreflang>` for each language the page
is in, and `x-default` for the main one; the build writes each language's pages and the
sitemap lists them all. A layout writes `<html lang={locale}>` from
`Publr.build.locale()`, and a switch from `Publr.build.languages()`, whose addresses are
absolute so no language's address is put before them.

A visitor's first page in the main language sends them to the same page in the first
language their browser asks for (`Accept-Language`) that the site has: `/about` to
`/pl/about`. Every page they open then records its language as their choice (the
`publr_language` cookie), so following the switch is choosing, and they are not sent
anywhere again. A static host without Publr serves the main language until the visitor
switches.

`publr languages save --detect_language false`, or Detect language in Settings › System ›
Languages, turns both off: no cookie, nobody is sent on, every address opens as it is.

## Building and serving

```
publr build [--out <dir>] [--url <base>]     every app as files, one folder each (default:
                                             ./output/<app>/): only what changed since the last
                                             build; --full for everything
publr serve                                  builds every page ahead of time (`.isr` pages on
                                             their first visit), then serves the files; a
                                             change drops the pages it reached, each built
                                             on its next visit and in the background
publr serve --dev                            builds each page on its first visit, nothing up
                                             front; caches nothing in browsers, tints islands
publr serve --dynamic                        as --dev, but builds nothing: every page drawn
                                             per request
publr serve --edge-max-age <s>               built files may stay at a CDN for <s> seconds
publr check-apps                             compiles every app; exits 1 naming the app and why
```

`zig build` runs `check-apps` on the binary it just built, so a template the engine
refuses fails the build with the engine's message instead of the first `serve`. A binary
built for another machine is checked where it runs.

### Serve modes

Two kinds of thing are built, each to a file of its own and in a pass of its own:

- **Static pages**: every route that is neither `.dynamic.publr` nor `.isr.publr`, one file
  per URL (`output/<app>/<path>/index.html`).
- **Static islands**: every component placed with `island`, one file per distinct set of
  literal props (`output/<app>/_islands/<key>.html`), shared by every page that places it.
  An island is built on its own, not through the pages that place it: one placed only on an
  `.isr` page, or on a `.dynamic` page, is built with the rest all the same. An island has no
  `.isr` form of its own.

`.isr.publr` pages are built on their first visit in every mode. `.dynamic.publr` pages and
dynamic islands are drawn per request in every mode, and so is a page that reads content
open to some readers only (members-only records), which is never written to a file.

| | at startup | a record changes | a template or app file changes |
|---|---|---|---|
| `publr serve` | every static page and static island brought up to date: nothing when nothing changed, the pages pending changes reached dropped, every page dropped when there is no build or another version of the app made it; the builder writes the dropped pages in the background | the pages that read it are dropped, `.isr` or not, each built on its next visit and by the builder; the static islands that read it are rebuilt at once | every page is dropped, each built on its next visit and by the builder; the islands, assets and public files are written again: a page built on its first visit (`.isr`) is built again on its next one |
| `publr serve --dev` | nothing built; a folder `publr serve` built is emptied first | the files that read it are dropped, nothing is rebuilt | every built file is dropped, nothing is rebuilt |
| `publr serve --dynamic` | no folder opened, nothing built | nothing to drop | nothing to drop |

Under `--dev` a dropped or missing page or island is built on its next visit or fetch, only
that one: a template change costs nothing until a page is opened, and pages nobody opens are
never built. `publr serve` drops the pages a change reached the same way, so a page is never
served from a file older than the change, and a page opened first is built on that visit;
then a builder beside the server (`publr pages-run`, a process of its own that `serve`
starts while pages wait and that ends when none do) writes every page still missing, so
the site is whole again ahead of its visitors and the server never builds pages between
requests. The builder leaves a page a visit already built, and a page a newer change
dropped while it was being drawn is drawn again, never written from what it replaced.
Each pass is a run of background work in the admin ("Rebuilding pages", what started it,
pages done of the total, the pages that failed and why): under the bell at the top right
while it runs, and under Settings › Background work; a run a newer change overtook (a
template edited again) ends as stopped, and the next one builds the rest. A template or app
file changed, a site with no build yet or one another version of Publr built, a plugin
turned on or off (a plugin may draw into any page), or a change too wide to plan, drops
every page of the apps at once, their islands, assets and public files written again, and
leaves the pages to the builder. In every mode but `--dynamic` a page whose file is missing
for any reason is built on its visit and served as the file (`X-Publr-Built: on-visit`); if
that build fails, the page is drawn per request instead. A browser may still show its copy
for up to a minute (`max-age=60`).

A folder `publr serve` dropped pages from holds `.publr-dropped` until the builder wrote
them all: `publr serve` takes it as current, while `publr build`, a static export, builds it
whole, so the export writes every page.

`publr serve` is for production (Publr Cloud runs it so). `--dev` is for local work: a big
site starts at once, and what it serves is built exactly as in production, by the same
renderer, recording the same dependencies, into the same files. So a page that is not
rebuilt when it should be shows up locally, and a page too large for a request's memory
still builds. `--dev` also sends `no-store` everywhere, tints every placed island, and marks a
page drawn for each visitor (one reading content open to some readers only) with a note on
the page; the server says so the moment a visit finds one. `publr serve` and `publr build`
list such pages when they start or finish, and Health (`publr health dynamic_pages`)
holds the full list.
`--dynamic` is `--dev` with nothing built: every page and static island drawn per request,
for telling a problem of the build or of the dependency index from a problem of the page.
A page drawn per request renders in the request's fixed memory, so a large one may fail
there that builds fine.

Each mode keeps only its own folder: `--dev` empties one `publr serve` built (its pages
carry the island tint and are never kept by browsers), and `publr serve` builds whole an
app whose folder `--dev` filled. The marker says which made it: `.publr-build` or
`.publr-on-demand`.

An app's build is a folder of its own: `output/www/index.html`, its islands under
`_islands/`, its generated assets and compiled stylesheet (`_app/app.css`), its public
files copied to the folder's root, its `sitemap.xml` at its own address (served by
`serve` too), and the marker that says what built it. A public file may not take a path
the build writes itself: `index.html` in any folder, `404.html`, `sitemap.xml`, `_app/`
or `_islands/`. Deployed alone, `output/www/` is a static site for the root; `output/docs/`
belongs under `/docs`. An app whose build fails answers 503 until a build after the next
publish succeeds; the other apps and the admin stay up.

`serve` prefers built files over rendering: a page or static island that has a file is
served with an `ETag` (`public, max-age=60`: kept a minute, then asked again before it is
shown, so a change reaches a visitor within a minute), a dynamic island or a
live page is rendered per request (`no-store`), assets generated by Publr under `/_app/`
carry a fingerprint (`?v=<token>`) and are immutable for a year. Public files keep
their literal URLs and are served from disk like built pages: kept a minute, then
revalidated by `ETag` (`304`, no body); they are never gated.
A font in `public/` (`.woff2`, `.woff`, `.ttf`, `.otf`) is kept a year: write its plain
address (`/fonts/inter.woff2`) in the templates and in `public/style.css`, and the pages
hold `/_app/public/<hash of the file>/fonts/inter.woff2`, which changes with the file. The
hashes are read when the app loads, so a font replaced on a running server is picked up by
`publr apps load`; until then the pages' address answers the new file with `no-store`. A
font that another stylesheet or script in `public/` names keeps its plain address on every
page, or a page would download it twice. The plain address goes on answering.
A page at a fixed path wins over a public file of the same path;
any other path is a public file before it is a `[slug]` page or the 404. Every build
copies public files and removes the copies it made of files since deleted, independently
of page generation; changing an image or a public script requires no Zig compilation and does
not invalidate generated pages. `public/style.css` is the exception: it is an input to
the app's compiled stylesheet, which every page with a `<head>` carries inline, and is never
served at `/style.css`; a template that links `/style.css` is refused when the app loads.
A stylesheet served as it is takes another name (`public/boutique.css`). A running server reads an app's public files from
`apps/<folder>/public` beside it (`--apps <dir>` names another folder). A public file of any
size is served, a large one (a video) sent from disk a piece at a time, as are ranges of it.

Behind a CDN that is purged whenever the project changes, `--edge-max-age <s>` lets it keep
built pages and static islands far longer than browsers do: they also carry
`CDN-Cache-Control: max-age=<s>`, which CDNs read before `Cache-Control`. Anything a
delivery gate made private carries `CDN-Cache-Control: no-store` instead, and what is
rendered per request (dynamic pages and islands) never carries one. So at the edge only
dynamic requests reach the server; each dynamic island a page places is one of them on
every view.

Behind such a CDN the purge is as surgical as the rebuild, and comes after it. Whatever
the CDN may keep from an app carries `Cache-Tag`: the app's name and, for a built page, a
static island, a public file or a 404, the app's name with its path (`www,www:/posts/hello`;
any other byte written `%XX`; a path too long to be a tag is left to the app's tag). The
dependency index logs what each build published: a page or island whose bytes changed or
that went away, and every app's name once its files are loaded again (templates, assets,
public files). `GET /_publr/published?since=<revision>` answers what was published after
that revision, `{"revision":…,"reset":false,"tags":[…]}`, or `reset` when the log no
longer reaches back so far; without `since`, the revision to start from. Whatever purges
the CDN reads it and purges those tags, so the edge drops a page once it changed on disk,
however it changed: a write, a queued job, a scheduled change, an app loaded. A page a
change dropped is published as it goes, and a new record's address too (a 404 the edge
kept there), so the edge never keeps a copy older than the change; the page's first visit
publishes it once more as it writes the file.

## What a publish rebuilds

Every render records what it read in the dependency index, tables in the
project's own database (`deps_*`) that every app shares: `record:<id>` for an entry,
`type:<handle>` and `records` for a query, `template:<app>/<path>` for every template it
went through, `asset:<app>` for the stylesheet it carries inline. A built page or island
is named with its app, `www:/posts/hello`, so the same path in two apps is two artifacts. A
`record.*` event that changes what visitors see raises the record's keys, from whichever
door the change came (admin, API, CLI): a publish, an unpublish, a delete, a restore, a
purge, and a save or status transition of a live record. An edit kept as pending changes, or a
save of a record no visitor sees, raises nothing; it is seen through a preview drawn on
request (`/admin/preview/<id>`, saved or not), never written to the built site. A changed record's
own page is drawn again by the `[slug]` routes of its type only. The server takes the batch once it has been quiet for a quarter
second and reaches exactly the artifacts the index names, each by its own app: `publr serve`
drops the pages, each built again on its next visit, and renders the static islands again;
`publr build` renders them all again. A changed post reaches its own page and whatever
lists it; a rebuild that produces the same bytes is not written; a page whose record is
gone is removed. Publish a post and the home page, the listing, the shared fragment and the
post's own page change; no other post page is touched.

The queue lives in the database, so a change made while no server ran (a CLI
publish, a migration script) waits there. The next `publr build` or
`serve` replays it and builds nothing more; when the queue is empty and
an app's folder's marker (`.publr-build`) carries the stamp of the app in the binary, it
does nothing for that app. A folder another version of the app built, or one built for
another `--url`, is built whole, and so is every app when the queue is too wide to plan, and
under `publr build` a folder `publr serve` dropped pages from.
`publr build --full` forces that. `publr serve` replays at startup as `publr build` does;
once running, a change drops the files it affects instead of rebuilding them, and their next
visit builds them again (under `--dev` the static islands too); a page whose file is missing,
for whatever reason, is built on its visit in every mode.

`publr project impact --type <handle> [--id <record>]` reads the index back: the
keys a change raises and every artifact that recorded one of them. The admin
shows the same, with what the apps' templates say about the type, in the
record editor's "What depends on this" dialog under `serve --dev`; see
[Admin](contributing/admin.md).
