# Content

How Publr models what it stores. The operations are documented in the CLI
reference ([content_type](cli/content_type.md), [record](cli/record.md),
[taxonomy](cli/taxonomy.md), [term](cli/term.md),
[status](cli/status.md)); the tables in [Database schema](contributing/schema.md).

A content type is data: a name and a list of fields, stored in the database,
editable at runtime. It has a kind: a **record type** holds any number of
records (posts, hotels, players); a **settings type** holds exactly one (the
homepage, the header, general options), created the first time it is opened; a
**component** holds none, its fields are a set for other types to reuse; a **media
type** holds files (below). (The
`settings` table is something else: the project's own key/value settings.) A
record has a page where an app's `[slug]` template reads its type, at the record's slug
([Apps](apps.md)): the templates decide, and a type has no setting for it. Who reads a
type's live records is its
access ([below](#access)): Anyone (a Public type), or only people signed in, holding a
role, or named, or no one but staff; either may have pages. A type lives in one
app or is Global, and is shared
with other apps or not: an app reaches the types living in it and the ones shared with it
([Apps](apps.md#where-a-type-lives)). A
type may have no fields yet: it is built up one field at a time. Any field but
a slug or a group may hold a list of values (`many`), a repeater a list of
field sets. Records take their title from the type's `title_field` when a
field of that name exists (a string, slug or email field, or a plugin kind that
allows titles); without one they are listed by id.

Field kinds are a registry, not a closed list: each kind is a descriptor (its
label and icon, the storage class its values take, which validation and
option controls it has, whether a field of it may be unique, title records or start records
with a default, its own check over a value, which kinds it converts from).
The core brings sixteen; a plugin adds its own (`pub const
field_kinds`, named `<plugin>.<kind>`), and the validator, the store, the
type editor and the record form read the descriptor. A value of any kind is
stored as one of five classes (`text`, `int`, `real`, `ref`, `long`), so the
tables never learn about a kind.

A **money** field holds an amount per currency, each in minor units of an ISO 4217
currency: `{ "GBP": 850, "EUR": 990 }` is £8.50 and €9.90. Each amount is its own integer
value at `price.GBP`, so lists filter and sort by `price.GBP` like any field. The site's
currencies (the main one first) are the only ones a money field takes; until a plugin names
them, any ISO 4217 code is taken. A plugin names them through the mod `money.currencies`,
the same for every plugin: `orders` always names the currency the shop charges in first,
and `money.main` answers it. It starts as the one the site's main language suggests (`pl`
PLN, `de` or `fr` EUR, `en-GB` GBP, `en` and any other USD) and is changed under Shop
settings › Currency (Settings › System › Currency without the shop) or with `orders
save_currency --currency PLN`. The `currencies`
plugin charges in nothing: it shows visitors estimates of prices in their own currency.
A plugin naming a currency may also say how it is written:
a symbol, a format such as `{symbol}{amount}` or `{amount} {code}`, the decimal separator
(`.` or `,`) and the thousands one (`,`, `.`, `'`, a space or none). What it leaves empty,
and every currency no plugin describes, is written exactly as CLDR (and browsers'
`Intl.NumberFormat`) writes money in the page's language, else the site's main language:
its symbol, separators, grouping, minus sign and where the symbol goes. `¥12,000`, `€6.50`,
`PLN 29.00` and `-$6.50` in English; `6,50 €`, `29,00 zł`, `1234,56 zł` and `12 345,67 zł`
in Polish (grouped only from five digits); `99,00 PLN` in German; `US$99.00` in British
English. A local sign (`zł`, `Kč`) is written only in its own language, the ISO code
elsewhere. How digits are grouped and the minus sign are always the language's. The number
of decimals is the currency's own (JPY none, KWD three).
The admin shows one input per currency, and templates write an amount with
`money(product.price)`.

A **text** field holds plain text or, with `options.text.format` `markdown`, Markdown: the
admin edits it with a preview, and a template prints it as HTML with `set:markdown`.

A **rich text** field holds HTML and says which formatting its editor offers
(`options.richtext.formats`: any of `bold`, `italic`, `link`; all three when unset, none for
plain paragraphs). The block editor keeps its own annotations in the value (`data-pb-*`
attributes, a block's settings in a `<script>`); a page that prints the value with
`set:html` gets it through the sanitizer, which drops them, so pages see plain markup.

A type is edited in a **form** (`editor` `form`, the default: one control per field) or
**visually** (`editor` `visual`): the block editor over one rich text field, the one
`editor_config` names (`{"field": "body"}`) or else the type's first. A visual type without
a single rich text field is refused. The block editor is being rebuilt (`../editor`); until
it lands, a visual type's records open in the form and rich text in a plain box.

A record is one record of one type in one status. Its document is a JSON
object shaped by the type's fields. It is validated on every write, except
that a draft (a record not live, or the pending changes of a live one) may leave
required values and the title empty: those are asked for when it goes live,
published or moved to a live status, refused under each field. It is stored
as rows, one row per field value (`records` + `record_values`). So every
field can be filtered and sorted (a `many` field is a list of values of its
kind, one row each), references and media are pointers to the
records they name, and Publr always knows where something is referenced. Reads
put the document back together from its rows. A field may be `unique`: no two
records of the type hold the same value, checked on every write like a slug. A
reference field says what purging the record it points at does to the pointer:
kept, refused, or cleared. Whether lists can filter and sort by a field is the field's
own: `filterable` (on unless turned off) and `sortable` (numbers, money, dates and times
by default, text and choices when asked), set in the field's settings or by its plugin. A
list's views only choose among them.

A **virtual** field is shown and read as if the record stored it, but works it out from
other records. The one kind so far, `referenced_by`, is the records of a type whose
reference field points here: a product's `variants` is every variant whose `product` is
the product.

```zig
.{ .name = "variants", .label = "Variants", .kind = "virtual", .many = true,
   .options = .{ .virtual = "referenced_by", .to = &.{"variant"}, .via = "product" } }
```

The variant's reference is the only truth: a variant made anywhere joins its product, and
one whose reference is cleared leaves it. What the field keeps is the order, the variants'
ids, saved like a multiple reference. Reads (`record get`, `record list` with documents,
queries, templates) give the full records in that order, the ones not yet ordered after in
the order they were made; only those the reader may read, one level deep, and the first 50
of them. A record with more lists the rest with a query of their type (`*[_type ==
"variant" && product == $id]`), a page at a time. A query works the field out only when it
reads it: when it names `variants`, or when whole records reach its answer; `*[_type ==
"product"]{ title, slug }` reads no variant at all.

The editor shows it as a multiple reference: a card per record, reordered, removed,
linked or created in the drawer. Saving the list writes the difference into the records
it names, each as the caller would save it: one left out has its reference cleared (or
this record taken out of a multiple one), one added points here. A record a single
reference holds elsewhere moves here after a confirmation. The reference changes in the
record's own status: a published variant moves at once, a draft stays a draft. A record
whose reference is required and single cannot be left without one: removing it from the
list moves it to the trash (restorable), after a confirmation.

Everything that has fields is a record of some type, in the same two tables:
records, authors, later media items. A type may be private
(`public: false`): only signed-in callers see it. A plugin declares the types
it needs in code (`.records`, each made with `publr.record.define`) and they are created when the
database opens; it may also keep state in fields on its own types. Plugins
extend storage by adding types and fields, never tables.

Publr records who created a record and who last changed it. Who gets credited
is content: a reference field to an `author` record, chosen by editors; only
users who have an author record can be picked.

Files are records too, of a **media type**: a content type of kind `media`, declared
only by core or a plugin, with a `title` field and, optionally, the file families it
takes (`families`: `image`, `pdf`...). Every file is a published record of one, with the
file's own facts (name, type, size, dimensions, key, hash) beside it in the `media` table,
written only on upload. The library is the core `media` type (title, alt text, caption,
credit, focal point), filed in at most one `media_folders` term and under any
`media_tags` terms. Others keep files apart from it: core's `ai_picture` holds the
pictures pasted into a conversation with the agent. Media types are kept out of Content,
its lists and the type list, and one type's files never show among another's: each shows
only where its owner draws it (the library on the Media page, chat pictures in their
conversation). A file of a Private media type other than the library is private: only
signed-in callers who may read the type open it (`media read`, `/media/<key>`). A type
kept to some staff roles (`publr.media.define(..., .{ .roles = &.{"nurse"} })`, or the
type's settings) is theirs and administrators' alone: to other staff its files are not
there, to open, name, change, remove or give away. Whoever sent a file, and whoever
`access give` names on it, still open that file. A media field points at
a record of the library. The editor's file chooser and picker offer only the
families a field takes; the other rules a media field carries (file size, image
dimensions) are not checked on save yet. See
[CLI: media](cli/media.md).

A file is served at `/media/<key>` on the site's own address. A plugin may serve the
site's media from another address (a CDN, or the site a copy was made from) through the
mod `media.base`: every media address Publr writes then starts there, resized copies too:
`media view` and `media list` answers, `media()` and `mediaUrl()` in templates, the
`/media/…` addresses in rich text and in a template's own attributes, and the admin's
library, pickers and previews. Nothing else changes, and `/media/<key>` is still served
here for whoever asks it.

An app's design is records too, of three core types kept out of Content's lists the same
way (the Design area is their admin, see [Apps](apps.md#templates-parts-and-patterns)):
`template` (`route`, the route's file such as `content/posts/[slug].publr`, its title;
`html`, what the block editor reopens; `output`, what the route's pages print),
`template_part` (`name`, `label`, `html`, `output`) and `pattern` (`name`, `label`,
`category`, `description`, `html`). Each record belongs to the app it overrides, and an
override counts only while it is published. An app's moodboard is the same: each card a
`moodboard_item` record of the app (`kind`, its place `x`, `y`, `w`, `h` as numbers, and
what its kind shows: `note`, `text`, `url`, `src`, `value`, `title`, `alt`, `family`,
`file`, `thumbnail`, `status`, `error`; a font's `weight` and `weight_max` as numbers and
`italic` as a yes or no; and `colors` and `fonts` as lists of text), read
and saved whole through [`design`](cli/design.md).

Two axes describe where a record is. **Status** is publication: a registry,
`draft`, `published`, `archived`, `trashed` in the core, moved by named transitions
(`publish`, `archive`; a plugin's own like `submit`; `trash`, `restore` and `destroy`
in every flow); `restore` takes a record back to the status it had (a published one to
where records start), `destroy` (or `record purge`) removes for good. **Changed** is editing: saving a live record
parks the document as a pending copy (`slot = pending` in the same value
rows) and marks the record `changed`; the live document stays until
`record publish` applies the copy or `record discard_changes` drops it.
Unpublish, archive and delete keep pending edits as they are, so nothing is
ever lost by moving status. Readers get both fields; "published with changes"
is `status = published, changed = true`, and a rule of thumb for plugins: if
it is about whether or when the record is live, it is a status; if it is a
grouping or an editing state, it is derived from records (release membership
via references, pending edits via `changed`).

## Access

Who reads live content without a staff role. A type's default is Anyone (Public), or the
`access` list in its definition: `signed_in`, `role:<name>`, `person:<user id>`; empty on
a Private type means no one but staff. A record or a file may have **access rows** of its
own instead, each a who (`anyone`, `signed_in`, a role, a person) and a status. A record
with rows is open by those alone; with none, by its type's default. Publishing a record
that follows its type writes no row.

Three more kinds of who come from the record itself or from plugins, named the same way in
rows and type defaults, and checked by core in the same query:

- **The person a record names**, `field:<name>` in a type's default (`field:buyer`): each
  record is open to the person whose id its field holds, whatever its rows say; rows only
  add others (an order shared with an accountant). The field holds text or a reference.
  "My orders" is then a plain list of orders: each reader gets their own.
- **A key a plugin says the reader holds**, `<plugin>:<key>` (`subscriptions:gold`,
  `geo:eu`): the plugin's `.access_keys` operation is asked once per request, with the
  reader and their request, and answers the keys on any condition of its own.
- **A plugin's rule**, `rule:<plugin>.<rule>`: its operation is asked about the records
  that name it, up to 256 at a time, and answers which it opens. A **static** rule answers
  every visitor alike (a launch switch, an outside catalog): it is asked once per record,
  its answers kept and built into pages, until its plugin calls `access.rule_changed`, when
  every page and static island that read such a record is drawn again. A **dynamic** rule
  is told the reader and the request and asked on every read; one that calls an outside
  service is never asked while the server draws a page, so content it gates goes in an
  island (`<X dynamic />`), which asks it once the page is shown. A rule that fails or does
  not answer opens nothing. A count over a rule asks it about every candidate.

Only a live status opens anything. Core's statuses are `scheduled`, `active` (live),
`suspended`, `expired` and `revoked`; plugins add their own (`.access_statuses`), with the
moves between them. Reads never look at a clock: time is the job queue's (a drip writes a
`scheduled` row and queues a job that makes it `active`), and lifecycle is transitions (a
pause is `active` to `suspended`, a refund is `revoked`). Every change is an event under
its operation's name ([`access`](cli/access.md)).

Staff whose roles reach a type read its records whatever access says. A part of a record
with readers of its own is a record of its own: a teaser open to anyone references a
members-only record holding the body. A record or file someone may not open stands in its
place as a restricted entry: its type, why (`sign_in`, `access`) and the type's message.
Lists leave such records out, with no placeholders.

A page whose reads depend on who reads them is never built: it is drawn for each visitor,
kept out of shared caches. A file open to anyone is cached for good; any other is checked
on every download. A preview can be viewed as anyone, someone signed in, a role or a person
(`?view_as=`): it shows what both you and they may read, never more.

**Site access** is an environment's own setting, never merged: Anyone, Signed-in people,
Staff only, or Roles. It is checked before any page, island, action or file; while it is
not Anyone every answer stays private, and a visitor not signed in is sent to sign in. A
plugin with `request.gate` decides who may open the pages under the prefixes its
`.request.gates` names.

## Languages and other dimensions

A field may hold a value per **combination of dimensions** beside its own: it lists the
dimensions it varies by (`"dimensions": ["languages"]`, or `["*"]` for every one the site
has). A value in a combination is stored under the field's name with the combination
appended, `name@languages=pl` beside `name` (two dimensions, a language and the A/B test
`hero`: `name@ab_test-hero=b,languages=pl`, sorted by name), in the same rows as any value;
the plain name holds the main value. A nested field carries the combination on its own segment
(`faq.question@languages=pl`), a group or repeater marked as a whole on its own
(`sections@languages=pl`, its items then a structure of their own). A record is one record
in every combination: a field that lists no dimension holds one value for all of them.

What a dimension is belongs to the plugin that declares it; the languages plugin declares
`languages`, and labels the field setting Translate. The core stores, validates (a
combination's value by the field's own rules, never required on a save), reads and picks them:

- Read whole (the admin, the API, `record get`), a document carries every combination
  beside its field.
- Read in a combination (a flag per dimension: `record get --languages pl --ab_test-hero b`,
  `record list --languages pl`; `"languages": "pl"` in JSON; and every page drawn under a
  language's address, in whatever a request hook chose), each field gives the
  combination's value, else falls back: within a dimension to the code without its region
  (`en-gb` reads `en`), then to its main value, the dimension with the lowest priority
  first, so Polish in variation `b` with no such value reads Polish. The listed title and
  slug follow. `--slug` with `--languages` matches that language's slug first.
- Each record says what of it goes live: every combination of the dimensions its fields
  vary by, but the ones it holds back (`record hold_back --id <id> --combinations
  languages=pl`, `held_back` in `record get`; the editor's "Goes live" ticks). A value the
  site adds later goes live. Held back where the dimension has pages of its own, the
  record is not at that address (not listed; not found); held back where a visitor is given
  a value (a variation), it reads as if the other dimensions were at their main values.
  A live record's choice waits with its pending changes (`pending_held_back`) until it is
  published, which checks it, or discarded; any other record's takes effect at once.
- Each field says how it holds each dimension it varies by, one choice per dimension:
  every value going live must be filled (`required_in`), an empty value shows nothing
  (`empty_in`), or (listed only in `dimensions`) an empty value shows what it falls back
  to. A missing required value refuses publishing (or a move to a live status) under its
  key, `Required in Polski`, but where the record holds that value back; a draft always
  saves. Nothing type-wide or site-wide.
- Changing a type keeps every combination's value; taking a dimension off a field drops its
  values in that dimension, asked first as removing a field with content is
  (`--drop_content`).

## Taxonomies

Classification is its own domain, apart from the content. A **taxonomy** is
the schema of its **terms**, as a content type is the schema of its records:
a handle, a name, whether it is public, and the fields a term carries (a name
and a slug to start with, and anything else: a colour, a cover image, a
description). Terms are documents with the lifecycle of records (statuses,
pending edits, revisions, versions), on their own tables (`taxonomies`,
`terms`, `term_values`), served by the same store and operation machinery:
`term create/get/save/list/publish/...` mirror `record ...`, and the admin
edits a term in the record editor. What a term has that a record has not is a
**parent**: in a `hierarchical` taxonomy terms form a tree (categories, up to
16 levels); a flat one is a list (tags).

A taxonomy never names the types it classifies: a content type lists its
taxonomies (`"taxonomies":[{"taxonomy":"topics"}]`), and a plugin's
`.register_taxonomies` puts one on other plugins' types by name or pattern
(`products.*`, `*`), listed beside the type's own as long as it matches. `single`
makes records take one term instead of several; `internal` keeps a taxonomy off
the site (no term pages, nothing in templates, a visitor's GROQ or an app's call;
on a type only by its name, never by a pattern). Every taxonomy on a type gives it
an implicit, locked field of kind `terms` named after the taxonomy (a plugin's
`blog.topic` as `blog_topic`); the type's own definition never stores it, it is
added whenever the definition is read and dropped whenever one is written. The
record's document holds the selected term ids under that field, as a reference
holds record ids. Taking a taxonomy off a type hides the field and keeps the
values and memberships, so ticking it again brings them back; a registration an
administrator takes off is kept on the type as `"removed":true`. A `terms` field
can also be authored on a type (`"options":{"taxonomy":"topics"}`), at any depth,
inside a group or a repeater: a form control like any other, and the taxonomy it
names leaves the sidebar. Filing a record under a term files it under every
ancestor as well: selecting `C` in `A > B > C` makes the record a member of
`A`, `B` and `C`, and filtering the type's records by `A` finds it. The
membership index (`record_terms`) keeps the selected terms and the ancestors
apart, follows the document's slot (pending edits, publish), and is rebuilt
for the records concerned when a term moves under another parent. A term
with children, or with records filed under it, cannot be purged.

In the admin a type's settings tick its taxonomies (one a plugin put there says
so; one the type's own plugin declares cannot be unticked), and a taxonomy's
settings list the types it is used by and who put it on each.
The terms of a record sit in the editor's sidebar, one section per taxonomy
on the type: a tree of checkboxes for a hierarchical taxonomy (ticking a
term ticks its ancestors, unticking one unticks what was filed below it), a
combobox for a flat one, a dropdown when the taxonomy takes one term. A
`terms` field of the form is drawn in the form itself, as checkboxes or a
dropdown.

Whenever a live document is replaced, the old one is kept as a **snapshot**
of kind `revision`: a frozen, read-only copy in its own table, never queried
by field, never edited, restored by a normal save. Plugins take snapshots of
their own kinds (`snapshot take`), prune them, and build releases, schedules
and environments on the same pieces: slots for parked copies, snapshots for
history, system types for their own records. They never add columns to the
core.
