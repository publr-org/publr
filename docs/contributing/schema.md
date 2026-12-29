# Database schema

Publr keeps everything in one SQLite file (`data/publr.db` by default), in
strict tables created by `src/lib/db/schema.sql` when the database opens. `schema.sql` is
the shape of a new database; a database made by any earlier release since 0.7.5 reaches
it through the chain of migrations (`src/lib/db/migrations/`, recorded in `migrations`),
run by the gate every open goes through ([Updates](../updates.md)). Ids are 24 hex
characters, times are Unix milliseconds, booleans are `0`/`1`. A record's, term's, user's,
internal record's or saved view's id is time-ordered: the millisecond it was made (12
characters), a counter within that millisecond (4), random (8). Sorted by id, rows are in
the order they were made; copies of a database merged later cannot collide.

The shape is deliberately small. Two tables carry the content of the whole
site, whatever a plugin adds: `records` (one row per thing: a record, an
author, later a media item) and `record_values` (one row per field value, in
a named *slot*: `live`, `pending`, or a plugin's own copy). A content type
says which fields a record has; the type is data (`content_types`), plugins
declare their own types in code and they are created when the database
opens. Plugins therefore extend storage by adding **types and fields, not
tables**. History is the other storage shape: `snapshots`, frozen read-only
copies of documents (revisions and whatever else a plugin archives). The rest
is authentication (`users`, `sessions`), site settings (`settings`), and the
full-text index (`record_search`).

Classification is the same shape once more, on its own tables: `taxonomies`
are the schemas of terms as `content_types` are of records, `terms` hold the
identity and lifecycle of a term (plus its parent), `term_values` its field
values per slot, `term_search` its full-text index. One store implementation
serves both domains; only the table names differ. `record_terms` joins the
two: every term a record is assigned to, in a slot, with its ancestors.

```mermaid
erDiagram
    settings {
        text key PK
        text value
    }
    users ||--o{ sessions : "signs in as"
    users {
        text id PK
        text email UK
        text role
        text password_hash
    }
    sessions {
        text id PK
        blob secret_hash
        text user_id FK
        integer expires_at
    }
    content_types ||--o{ records : "shapes"
    content_types {
        text id PK
        text handle UK
        integer public
        text definition
    }
    records ||--o{ record_values : "has values (per slot)"
    records ||--o{ record_search : "indexed by"
    records ||--o{ snapshots : "frozen copies of"
    records {
        text id PK
        text type_id FK
        text status
        integer changed
        integer version
        text created_by
        text updated_by
    }
    record_values }o--o| records : "points at (kind = ref)"
    record_values {
        text record FK
        text slot
        text type_id
        text field
        integer ordinal
        text kind
        any value
    }
    record_search {
        text text
        text record
        text slot
        text type_id
        text field
    }
    snapshots {
        text record
        integer seq
        text kind
        integer at
        text by
        text document
    }
    taxonomies ||--o{ terms : "shapes"
    taxonomies {
        text id PK
        text handle UK
        text definition
    }
    terms ||--o{ term_values : "has values (per slot)"
    terms ||--o{ terms : "parent of"
    terms {
        text id PK
        text type_id FK
        text parent_id FK
        text status
    }
    term_values {
        text record FK
        text slot
        text field
        any value
    }
    records ||--o{ record_terms : "assigned to"
    terms ||--o{ record_terms : "members"
    record_terms {
        text record FK
        text slot
        text field
        text term FK
        integer explicit
    }
```

`settings` stands alone: a key/value table the core and plugins read one row
at a time; it is not a record.

## `settings`

Site-wide key/value settings, one row per setting, written by the core
(`site.init` records `site.initialised_at`), later by the settings operations
and by plugins under their own dotted prefix (`seo.default_image`).

| Column | Type | Meaning |
|---|---|---|
| `key` | text, primary key | Setting name, dotted (`site.initialised_at`) |
| `value` | text | The value as text |
| `updated_at` | integer | Last write |

Publr keeps two of its own here. `publr.release` is the release that last opened the
database; when another one opens it, the whole site is backed up first. The gate writes it
([updates.md](../updates.md)).

## `migrations`

Every migration this database has been through, core's and each compiled-in plugin's. A
fresh database records every migration its release knows, since `schema.sql` already has
their result. A row the opening release does not know means a newer release migrated it.
Core's chain starts at 0.7.5, whose `schema.sql` is its baseline: the rows `publr 0.3.0`
and `publr 0.4.0`, which releases before it recorded, stay for those releases and are
neither run nor unknown to later ones.

| Column | Type | Meaning |
|---|---|---|
| `source` | text | `publr`, or the plugin the migration belongs to |
| `name` | text | The release it reaches (`0.8.0`), or `unreleased` during development |
| `sha256` | text | The migration file's SHA-256 when it ran; an unreleased one runs again when it changes |
| `one_way` | integer 0/1 | It dropped, renamed or rewrote what people made |
| `applied_ms` | integer | When it ran |

Primary key `(source, name)`.

## `users`

Accounts. What an account may do is its roles (`user_roles`). An account
without a password hash and without an identity (`identities`) is inactive: it
was created with a set-password link and cannot sign in until the link is
redeemed.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Account id |
| `email` | text, unique | Sign-in email, lowercased and trimmed |
| `display_name` | text | Name shown in the admin |
| `password_hash` | text, nullable | Argon2id PHC string; null while inactive, or when a provider is the only way in |
| `password_token_hash` | blob, nullable | SHA-256 of the current set-password token |
| `password_token_expires_at` | integer, nullable | When that token stops working |
| `created_at`, `updated_at` | integer | Timestamps |

A database made before `user_types` may carry a `user_type` column here; nothing reads it.

## `user_types`

The types of user a plugin registers (`customer`) that an account holds, one row each, any
number of them; staff accounts hold them too (an administrator who is also a customer).
Deleting a user removes their rows.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, references `users` | Whose type; cascades on delete |
| `user_type` | text | The type's name |

Primary key `(user_id, user_type)`. Index `user_types_user_type (user_type, user_id)`: each
type's list.

## `user_type_counts`

How many accounts each type of user has. Kept by triggers on `user_types`.

| Column | Type | Meaning |
|---|---|---|
| `user_type` | text, primary key | The type, as in `user_types` |
| `n` | integer | How many |

## `users_of_no_type`

The accounts of no type: staff, with the accounts holding a role no type gives. Kept by
triggers on `users` and `user_types`, so a page of staff never goes through every customer.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, primary key | The account |

## `user_roles`

The roles an account holds, one row each, at most 16 per account. A name with
no row in `roles` grants nothing. Deleting a user removes their rows; removing a
role removes its holders' rows.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, references `users` | Whose role; cascades on delete |
| `role` | text | The role's name |

Primary key `(user_id, role)`. Index `user_roles_role (role, user_id)`: how
many accounts hold `admin` (the last one stays).

## `roles`

Every role: core's `admin`, `editor` and `contributor`, the ones plugins declare,
and the ones the site makes. At most 64. `admin` grants `*` and never changes.

| Column | Type | Meaning |
|---|---|---|
| `name` | text, primary key | `[a-z][a-z0-9_]*`, 1 to 96 characters |
| `label` | text | As the admin names it |
| `description` | text | One sentence, up to 200 characters |
| `owner` | text | `core`, the plugin that declared it first, or empty for the site |
| `created_at`, `updated_at` | integer | Timestamps |

## `role_grants`

What a role lets its holders call, one grant each, at most 128 per role: an
operation (`record.save`), a namespace (`record.*`), `*`, or any of these after
`!` to take names back.

| Column | Type | Meaning |
|---|---|---|
| `role` | text, references `roles` | Whose grant; cascades on delete |
| `pattern` | text | The grant |

Primary key `(role, pattern)`.

## `role_declarations`

What each owner's code declared, as last applied: the row with an empty
`pattern` records that the owner declared the role, the others its grants. A
later declaration adds only the grants the previous one lacked, so what the site
took away stays away; `role reset` puts a role back to what its declarations
grant.

| Column | Type | Meaning |
|---|---|---|
| `owner` | text | `core` or a plugin's name |
| `role` | text | The role's name |
| `pattern` | text | A declared grant, or empty for the role itself |

Primary key `(owner, role, pattern)`. Index `role_declarations_role (role, owner)`.

## `sessions`

Signed-in sessions. The client holds `id.secret`; only the hash of the
secret is stored. Rows slide (expiry extends on use) and are removed by
sign-out, expiry cleanup, or the per-user cap (32 newest kept). Deleting a
user removes their sessions.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Session id (the public half of the token) |
| `secret_hash` | blob | SHA-256 of the secret half |
| `user_id` | text, references `users` | Whose session; cascades on delete |
| `expires_at` | integer | Absolute expiry |
| `created_at` | integer | When it was created |

Indexes: `sessions_user_id (user_id)`, `sessions_expires_at (expires_at)`.

## `views`

A user's saved views of the content list: a name over a view, kept as the JSON
`view create` takes: types, filter clauses, search, order, columns, page size and the
fields offered to filter and order by (`{"types":["order"],"type_view":true,
"clauses":[{"key":"field.total","operator":"more","value":"4999"}],"order":"-number"}`),
`me` and relative days resolved when the list is drawn.
Private: listed, read and changed by the owner alone. Deleting a user removes
their views. Up to 64 per user.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | View id |
| `user_id` | text, references `users` | Whose view; cascades on delete |
| `name` | text | The name the sidebar shows, up to 80 characters |
| `query` | text | The filters, as JSON |
| `created_at`, `updated_at` | integer | Timestamps |

Indexes: `views_user (user_id, name)`.

## `rail_pins`

The pages a person pinned to their rail, below the fixed Content, Media and Build, in the
order pinned. Each is a reference: a core page (`plugin` empty, `page` like
`settings/users`) or a plugin's page or section (`plugin` and its `page`,
`section/<handle>` for a section). Drawn only while the page exists and the person may see
it. Up to 16 per person. Deleting a user removes their pins.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, references `users` | Whose rail; cascades on delete |
| `plugin` | text | The plugin whose page it is; empty for a core page |
| `page` | text | The page |
| `position` | integer | Its place on the rail, from the top |
| `pinned_at` | integer | When it was pinned |
| `hidden` | integer | 1: not a pin but the person's note that they hid a pin made for everyone |

Primary key: `(user_id, plugin, page)`.

## `shared_rail_pins`

The pages administrators pinned to everyone's rail, drawn on each person's rail before
their own pins unless they hid one (`rail_pins.hidden`). Up to 16.

| Column | Type | Meaning |
|---|---|---|
| `plugin` | text | The plugin whose page it is; empty for a core page |
| `page` | text | The page |
| `position` | integer | Its place among everyone's pins |
| `pinned_at` | integer | When it was pinned |

Primary key: `(plugin, page)`.

## `shared_views`

Saved views administrators made for everyone: listed under their type for every person,
copied by anyone, changed and deleted by administrators. The same JSON as `views`. Up to
64.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | View id |
| `name` | text | The name the sidebar shows, up to 80 characters |
| `query` | text | The view, as JSON |
| `created_by` | text | The administrator who made it |
| `created_at`, `updated_at` | integer | Timestamps |

## `default_views`

The view a type's list starts at, as saved over its plugin's (`.data_view`): a person's
own, or everyone's when `user_id` is empty, which administrators save. A person's wins over
everyone's; Reset to default removes the row. The same JSON as `views`. Deleting the user
or the type removes it.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, references `users` | Whose default; null for everyone's; cascades |
| `type_id` | text, references `content_types` | The type whose list; cascades |
| `query` | text | The view, as JSON |
| `updated_by` | text | Who saved it |
| `updated_at` | integer | When |

Indexes: `default_views_owner (ifnull(user_id, ''), type_id)`, unique.

## `ai_conversations`

A person's conversations with a model from the admin's Build page, one per prompt: what
they asked, the provider and model that answered, the access the agent ran with, where
the turn is, and its last words. Private: listed and read by the person alone. Deleting a
user removes their conversations and steps.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Conversation id |
| `user_id` | text, references `users` | Whose conversation; cascades on delete |
| `prompt` | text | What the person asked, up to 16 KiB |
| `provider`, `model` | text | Who answered, as the provider names its model |
| `scope` | text | The agent's access: `read`, `drafts` or `write` |
| `state` | text | `running`, `stopping`, `finished`, `stopped` or `failed` |
| `answer` | text | The model's last words, once the turn is over |
| `device_id` | text | The device the turn ran as, revoked when it ended; empty before it began |
| `input_tokens`, `output_tokens` | integer | What the conversation cost so far, every turn added, as the provider counted |
| `created_at`, `updated_at` | integer | Timestamps |
| `draft` | text | The words the model is writing, so far, while it writes them; empty once they are a step |
| `cached_tokens` | integer | Of the input tokens, how many the provider read from its cache (at a fraction of the price) |

Indexes: `ai_conversations_user (user_id, created_at)`.

## `ai_steps`

A conversation's steps in order: each follow-up the person asked, each time the model
said something on the way, each command it ran, and its answer to each ask. Up to 512 per
conversation.

| Column | Type | Meaning |
|---|---|---|
| `conversation_id` | text, references `ai_conversations` | Whose step; cascades on delete |
| `position` | integer | Its place, from 1 |
| `kind` | text | `asked`, `said`, `ran` or `answered` |
| `summary` | text | One line, up to 300 bytes: what a command did ("Created content type Recipe"), or the first line said |
| `detail` | text | The whole of it, up to 16 KiB: what was said, what the command answered |
| `failed` | integer | 1 when the command failed |
| `href` | text | The admin page that shows what it changed; empty for none |
| `at` | integer | When it happened |

Primary key: `(conversation_id, position)`.

## `ai_pictures`

The pictures the person attached to an ask, which the model sees with it: each a chat
picture (a file of the `ai_picture` media type, private, never in the library), uploaded
as it was attached. Up to 8 per ask.

| Column | Type | Meaning |
|---|---|---|
| `conversation_id` | text, references `ai_conversations` | Whose; cascades on delete |
| `asked` | integer | The ask it came with: 0 for the first, else the `asked` step's position |
| `ordinal` | integer | Its place among that ask's pictures, from 0 |
| `media_key` | text | The file's key (`ai_picture/2026/10/pasted-5d3752.png`) |

Primary key: `(conversation_id, asked, ordinal)`. A picture whose file is gone is left
out of the turns after.

## `ai_activity`

What a running turn's agent is doing right now, between the steps: waiting for the model,
or running one call. The workspace shows it with how long it has taken, so a long model
reply never looks like a stall. One row per conversation, removed when the turn ends.

| Column | Type | Meaning |
|---|---|---|
| `conversation_id` | text, references `ai_conversations` | Whose; cascades on delete |
| `doing` | text | One line, up to 120 bytes: "Thinking", "Running publr media import" |
| `since` | integer | When it began |

Primary key: `conversation_id`.

## `ai_browsers`

The person's browser lending the agent its hands: one row per conversation whose workspace
has the Publr extension, holding the one browser call in flight. Calls go one at a time,
so only the latest is kept; the row is emptied when the turn ends.

| Column | Type | Meaning |
|---|---|---|
| `conversation_id` | text, references `ai_conversations` | Whose; cascades on delete |
| `ready_at` | integer | When the workspace last said the extension is there; 0 when it never did |
| `number` | integer | The latest call's number, from 1 |
| `state` | text | `idle`, `pending` (waiting for the browser) or `answered` |
| `call` | text | The call as the agent made it: a JSON object with its `action` |
| `answer` | text | What the browser answered, up to 48 KiB |
| `failed` | integer | 1 when the browser could not do it |
| `picture` | text | A screenshot with the answer: a base64 JPEG, up to 176 KiB; empty for none |

Primary key: `conversation_id`.

## `removals`

What an agent asked to remove for good, gathered for its person to review: one list per
device while it waits (a conversation's agent, or a person's own). The person keeps what
should stay and removes the rest, as themselves; then the list is done.

| Column | Type | Meaning |
|---|---|---|
| `id` | text | Its id |
| `user_id` | text, references `users` | Whose list: the person the device acts for; cascades on delete |
| `device_id` | text | The device that listed it |
| `conversation_id` | text | The conversation whose agent listed it; empty for another device |
| `state` | text | `waiting` or `done` |
| `created_at`, `updated_at` | integer | Timestamps |

Index: `(user_id, state, created_at)`.

## `removal_items`

One thing on a removal list: the removal as it was asked for, in words, and what came of it.
Up to 100 per list.

| Column | Type | Meaning |
|---|---|---|
| `removal_id` | text, references `removals` | Its list; cascades on delete |
| `position` | integer | Its place, from 1 |
| `operation` | text | The operation that removes it (`record.purge`) |
| `input` | text | The operation's input as it was asked, JSON: what runs when the person confirms |
| `label` | text | What goes, in words ("Content type Product") |
| `detail` | text | What goes with it ("and its 12 records") |
| `blocked` | text | Why it never goes this way, and how to do it by hand; empty when it may |
| `state` | text | `waiting`, `removed`, `trashed` (moved to the trash instead), `kept`, `failed` or `blocked` |
| `message` | text | Why a removal failed |

Primary key: `(removal_id, position)`.

## `approvals`

What a device (an agent) asked a plugin to be granted that only a person may grant: its
high-tier requests (`operations/approval.zig`). One waiting approval per device; what it
asks next joins it, one item per plugin and request. The person approves all of it or
refuses it, in the admin (`/admin/approvals/<id>`) or in the agent's own terminal; each
item is then granted through `plugin.set_grant` as that person.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | The approval |
| `user_id` | text | The device's person, who decides |
| `device_id`, `device_name` | text | The device that asked, as its person named it |
| `conversation_id` | text | The agent conversation it came from, if any |
| `state` | text | `waiting`, `approved` or `refused` |
| `created_at` | integer | When it was opened |
| `decided_by`, `decided_at` | text, integer | Who decided, and when |
| `session_id` | text | Unused since 0.10's session modes were removed; always empty |

## `agent_sessions`

Unused: 0.10's agent session modes were removed. The table stays until a one-way
migration drops it.

## `approval_items`

Primary key `(approval_id, position)`: `plugin`, `key` (the request),
`sentence` (what it lets the plugin do), `input` (the `plugin.set_grant` input that grants
it), `state` (`waiting`, `granted`, `refused`, `failed`) and `message` (why one failed); `tier`
is unused since 0.10's session modes were removed.

## `trash`

A copy of what a removal took, kept until the trash empties it: anything removed (a
content type, taxonomy, field group, plugin, media file, user, secret or app file) and
everything a delete of it takes along. Restoring writes the copy
back and drops the entry.

| Column | Type | Meaning |
|---|---|---|
| `id` | text | Its id |
| `kind` | text | `content_type`, `taxonomy`, `field_group`, `plugin`, `plugin_data` (one piece of an uninstalled plugin's data, keyed `<plugin>/<piece>`), `media`, `user`, `secret` or `app_file` |
| `key` | text | What it was: the definition's id, the group's handle, the plugin's name |
| `label` | text | In words ("Content type Recipe, and its 12 records") |
| `removed_by` | text | The person who removed it, or whose agent did; empty for the operator |
| `device_id` | text | The device that removed it; empty for a person |
| `conversation_id` | text | The conversation whose agent removed it; empty otherwise |
| `removed_at` | integer | When |
| `keep_until` | integer | When it goes for good (`trash.keep_days` after) |
| `copy` | text | The rows, JSON: each table's rows, parents first, blobs as hex; for an app file, its path and text |
| `files` | text | The media files it set aside in the library's `.trash/` folder, by key, one per line |

Index: `(removed_at)`.

## `health_kept`

Health's "Keep as is": a broken reference someone chose to leave. A row keeps its case
(`health_cases`) out of the list until something about it changes (the reason, or how many
records point).

| Column | Type | Meaning |
|---|---|---|
| `target` | text | The record pointed at, by id |
| `app` | text | For a type no longer shared, the app whose records point at it; empty otherwise |
| `reason` | text | `deleted`, `gone` or `not_shared`, as it was when kept |
| `holders` | integer | How many records pointed at it then |
| `kept_at` | integer | When |

Primary key `(target, app)`.

## `record_pointers`

How many records of each type point at each target (a record, a term, a person), in a live
or pending value, those in the trash left out. Kept by triggers on `record_values` and
`records`, never written by Zig: whether a target is broken, and for how many, is known
without reading who points at it.

| Column | Type | Meaning |
|---|---|---|
| `target` | text | What is pointed at, by id |
| `type_id` | text | The type of the records pointing |
| `holders` | integer | How many of them; a row without any is removed |

Primary key `(target, type_id)`, without rowid. `record_pointers_type (type_id)`: one type's.

## `type_unshared`

The types whose records may not point at another type's, because it is not shared with
their app. Kept by triggers on `content_types` when a definition's app, kind or sharing
changes; media is open to every app and never a target here.

| Column | Type | Meaning |
|---|---|---|
| `holder` | text | The type pointing |
| `target` | text | The type it may not point at |
| `app` | text | The app the holder lives in; `''` for a Global type |

Primary key `(holder, target)`, without rowid. `type_unshared_target (target, app)`: whose
records a case is about.

## `health_cases`

Health's broken references, one row per target and, when its type is not shared, per app
whose records point at it. Kept by triggers, never written by Zig: whatever changes about a
target (who points at it, the target itself, its type's sharing, a keep), its rows are worked
out again by `health_cases_again`, the one place that says what is broken. Health reads a
page of them, however many records and links the site holds.

| Column | Type | Meaning |
|---|---|---|
| `target` | text | What is pointed at, by id |
| `app` | text | For a type not shared, the app whose records point at it; empty otherwise |
| `reason` | text | `deleted`, `gone` or `not_shared` |
| `holders` | integer | How many records point at it |
| `kept` | integer | 1: someone left it as it is and nothing changed since (`health_kept`) |

Primary key `(target, app)`, without rowid. `health_cases_open (target, app)`: those not kept.

## `health_totals`

How many of Health's cases are open and how many are kept: what the Settings menu shows,
two rows read. Kept by triggers on `health_cases`.

| Column | Type | Meaning |
|---|---|---|
| `kept` | integer, primary key | 0: open; 1: kept |
| `n` | integer | How many |

## `secrets`

Values plugins name but never hold (API keys and the like), pasted under Settings ›
Secrets. Each is sealed in the system vault (XChaCha20-Poly1305 with the vault's key, bound
to its name; see `vaults`), whose key is sealed with the project's key, kept outside the
database: `PUBLR_SECRET_KEY`, else `secret.key` beside the database
file (mode 0600, made when the first secret is kept), in clear or encrypted in place by
passkeys (`operations/site_key.zig`: one line per passkey, the key wrapped by what its PRF
extension answers, and one `recovery` line, the key wrapped by a key derived from a
160-bit recovery code shown once and never kept; decrypted into `publr serve`'s memory
alone). The database alone reveals nothing;
losing the key loses what was pasted. A value still sealed with the project's key itself,
as secrets were before they moved into the system vault, opens with it and is sealed in
the system vault the first time it is read (`operations/vault.zig` `open_in_system`). An environment variable of the same name wins over
what is kept here. A value is never read back out, only filled into a plugin's request as
it leaves.

| Column | Type | Meaning |
|---|---|---|
| `name` | text, primary key | `STOCKS_API_KEY`: capitals, digits and underscores |
| `sealed` | blob | The nonce, the encrypted value and its tag |
| `updated_at` | integer | When it was last set |

## `media_facets`

What the media library counts each file under, one row each: `all`, the `month` it was made
in (`2026-12`), `unsorted` (in no folder), `unreviewed`, each of its `media_folders` (the ones
above too) and `media_tags`. A file in the trash has none. Kept by triggers, never written by
Zig: whatever changes about a file, its rows are worked out again by `media_facets_again`.

| Column | Type | Meaning |
|---|---|---|
| `record` | text | The file |
| `part` | text | What it is counted under |
| `value` | text | The month, the folder or the tag; empty otherwise |
| `type_id` | text | Its media type |
| `private` | integer | Whether only signed-in people open it |

Primary key `(record, part, value)`, without rowid.

## `media_counts`

How many files each part of the library holds, from `media_facets` by triggers: what the
library shows beside its folders, tags and months when nothing else narrows it.

| Column | Type | Meaning |
|---|---|---|
| `type_id`, `part`, `value`, `private` | | As in `media_facets` |
| `n` | integer | How many; a row without any is removed |

Primary key `(type_id, part, value, private)`, without rowid.

## `vaults`

The vaults Publr holds a key for (`.encrypted = .at_rest`), each key random and sealed with
the project's key (XChaCha20-Poly1305, bound to `vault:<name>`), made the first time
something is sealed in it. The project's key seals nothing else: secrets and connection
tokens are in the `system` vault, as are the records and fields `.encrypted = true` puts
there. A file in such a vault is sealed on disk (`model/sealed_file.zig`) and opened
only as it is served to someone who may read it. A vault that is end to end has no row:
only its holders' devices have its keys.

| Column | Type | Meaning |
|---|---|---|
| `name` | text, primary key | `system`, or `<plugin>.<vault>` |
| `sealed` | blob | The vault's key: the nonce, the encrypted key and its tag |
| `created_at` | integer | When it was made |

## `person_keys`

Each person's key pairs for end-to-end vaults, one per browser they use, made there: the
public half in clear, so others can wrap a vault's key for it. The private half stays in
that browser (`locked`, `credential` and `salt` say `this-browser`). Publr never holds it
open. At most 32 per person: past that the oldest is forgotten, with what was wrapped for it.

| Column | Type | Meaning |
|---|---|---|
| `user_id` | text, references `users` | The person; cascades on delete |
| `key_id` | text | The key's id: the first 16 bytes of the public key's SHA-256, hex |
| `public_key` | text | The public key, base64 (an uncompressed P-256 point) |
| `locked` | text | Their private key locked with the passkey, base64 (nonce and sealed PKCS #8) |
| `credential` | text | The passkey that unlocks it, its id in base64 |
| `salt` | text | What the passkey is asked with, base64 |
| `created_at` | integer | When it was kept |

Primary key `(user_id, key_id)`.

## `vault_members`

Who holds each end-to-end vault a plugin opened for something (`instance`, a chat's
conversation): the vault's key wrapped for each of each member's keys, so only their
browsers unwrap it. A key a member's browser has none for yet is let in by the next member's
browser that opens the vault; a wrap once given is never replaced.

| Column | Type | Meaning |
|---|---|---|
| `vault` | text | The vault, `<plugin>.<name>` |
| `instance` | text | What it was opened for |
| `user_id` | text, references `users` | The member; cascades on delete |
| `key_id` | text | Which of their keys it is wrapped for |
| `wrapped` | text | The vault's key wrapped for it, base64 |
| `added_by` | text | The member who let them in |
| `added_at` | integer | When |

Primary key `(vault, instance, user_id, key_id)`. Index `vault_members_user (user_id, vault)`.

## `role_keys`

A key pair for each role an end-to-end vault names (`.visibility`), made in the browser of
the first person holding the role: the public half in clear, so anyone's browser wraps a
vault's key for the role. Its private half is only in `role_key_holders`, wrapped.

| Column | Type | Meaning |
|---|---|---|
| `role` | text, primary key | The role |
| `public_key` | text | Its public key, base64 (an uncompressed P-256 point) |
| `made_by` | text | Who made it |
| `made_at` | integer | When |
| `next_public_key` | text | While a new key is on its way, vault by vault: its public half; empty otherwise |

## `role_key_holders`

A copy of a role's private key for each person holding the role (administrators too),
wrapped for each of their keys. A holder's browser gives the copies; when nobody holds one
any more the next holder makes a new key pair, and when someone holding a copy loses the
role a holder's browser replaces the key, sealing every vault the role holds again.

| Column | Type | Meaning |
|---|---|---|
| `role` | text | The role |
| `user_id` | text, references `users` | Who holds the copy; cascades on delete |
| `key_id` | text | Which of their keys it is wrapped for |
| `wrapped` | text | The role's private key (PKCS #8) wrapped for it, base64 |
| `added_by` | text | Who gave it |
| `added_at` | integer | When |

Primary key `(role, user_id, key_id)`.

## `role_key_next`

The copies of a role's next key, while it is on its way: the same columns as
`role_key_holders`, wrapped for each key of everyone holding the role when it began. They
become `role_key_holders` in the write that seals the last vault.

| Column | Type | Meaning |
|---|---|---|
| `role` | text | The role |
| `user_id` | text, references `users` | Who the copy is for; cascades on delete |
| `key_id` | text | Which of their keys it is wrapped for |
| `wrapped` | text | The next private key (PKCS #8) wrapped for it, base64 |
| `added_by` | text | Who made it |
| `added_at` | integer | When |

Primary key `(role, user_id, key_id)`.

## `vault_roles`

An end-to-end vault's key wrapped for each role it names, beside the fingerprint of that key
(`holder`), which finds the vault from a record sealed with it.

| Column | Type | Meaning |
|---|---|---|
| `vault` | text | The vault, `<plugin>.<name>` |
| `instance` | text | What it was opened for |
| `role` | text | The role |
| `wrapped` | text | The vault's key wrapped for the role's public key, base64 |
| `holder` | text | The first 16 bytes of the vault key's SHA-256, hex |
| `added_by` | text | The member who wrapped it |
| `added_at` | integer | When |
| `next_wrapped` | text | While the role's next key is on its way: the vault's key wrapped for it; empty until this vault is sealed for it |

Primary key `(vault, instance, role)`. Index `vault_roles_holder (holder)`.

## `connections`

A plugin's connection to an account elsewhere (OAuth 2), one row per plugin and connection
once an administrator started it. The tokens are the plugin's own secret: sealed in the
system vault like `secrets` (bound to the plugin and the secret's name; one still sealed
with the project's key moves in when it is read), filled only into that plugin's
requests, never read back. The code the provider sent back waits sealed in `pending` until
the queued swap takes it. With a relay, the relay's address waits with it.

| Column | Type | Meaning |
|---|---|---|
| `plugin` | text | The plugin that declares it |
| `name` | text | The connection's `.name`; primary key with `plugin` |
| `status` | text | `connecting`, `connected` or `failed` |
| `message` | text | Why it failed, in the provider's words |
| `access` | blob | The sealed access token; empty until connected |
| `refresh` | blob | The sealed refresh token; empty when the provider gave none |
| `expires_at` | integer | When the access token runs out; 0 when the provider did not say |
| `pending` | blob | The sealed code, verifier and return address, until swapped |
| `connected_by` | text | The administrator who connected it |
| `updated_at` | integer | When it last changed |
| `relay` | text | The relay the tokens came through and are refreshed through; empty for the owner's own app |

## `merge_states`

Every state of a unit (a record, a type, a file) a merge has read or made, kept once by its
hash in the copy's own database: what a change, a review or a write names a state by. The
empty hash is a unit that is not there.

| Column | Type | Meaning |
|---|---|---|
| `hash` | text | The state's hash; primary key |
| `state` | text | The unit's state as merge reads it |

## `merge_held`

The state the last merge written in this copy left each unit in: a copy still holding it has
changed nothing since, so a merge between the two sees one side's change. Written by a merge and
a promotion; a rollback or a revert forgets the units it takes back, and a pull that is all in
forgets every one, as the copy's base is new.

| Column | Type | Meaning |
|---|---|---|
| `unit` | text | The unit (`record:<id>`, `app:<name>`); primary key |
| `hash` | text | The state's hash, as in `merge_states` |

## `merge_resolutions`

How a person settled a merge's conflicts, kept in the copy merged into until the merge is
made: one row per conflicting part, with the two states it was settled against. A row whose
unit changed on either side since no longer fits and is dropped, so the unit is settled
again.

| Column | Type | Meaning |
|---|---|---|
| `branch` | text | The branch merged in; primary key with `unit` and `part` |
| `unit` | text | The unit in conflict |
| `part` | text | The part of it (a field) |
| `take` | text | `ours`, `theirs` or `values` |
| `chosen` | text | The values taken, as JSON, when `take` is `values` |
| `ours` | text | The hash of the target's state it was settled against |
| `theirs` | text | The hash of the branch's state it was settled against |
| `at` | integer | When it was settled |
| `by` | text | Who settled it |

## `merge_reviews`

What the people reviewing a branch said about it, kept in the branch, one row per review.
The last verdict stands unless withdrawn; once the branch changes past it, the review shows
again.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Its order; primary key |
| `branch` | text | The branch reviewed |
| `status` | text | `approved`, `needs_changes`, `commented` or `withdrawn` |
| `body` | text | What they wrote |
| `seq` | integer | The branch's newest write when they said it |
| `at` | integer | When |
| `by` | text | Who |

## `merge_diff`

A branch's diff kept as it is built, in the branch's own database: each unit the branch
touched since it was made, merged three ways against its base and the copy it merges into,
one row each. Queued work (`merge_diff`) fills it as the branch is written; the review reads
a page of it in order and counts it with `COUNT()`.

| Column | Type | Meaning |
|---|---|---|
| `unit` | text | The unit (`record:<id>`, `term:<id>`, `content_type:<handle>`); primary key |
| `rank` | integer | Its kind's place in the review's order |
| `kind` | text | `content` or `structure` |
| `grp` | text | Its content type's or taxonomy's handle; empty for the rest |
| `label` | text | Its name, as the review shows it |
| `change` | text | `added`, `changed` or `removed`; `same` for a unit written and left as the base has it, `skipped` for one merging does not move |
| `detail` | text | What changed, in a few words |
| `base` | text | The hash of its state in the base |
| `theirs` | text | The hash of its state in the branch |
| `ours` | text | The hash of its state in the copy merged into |
| `merged` | text | The hash of its state merged |
| `conflicts` | text | The parts in conflict, a JSON list of names |
| `unchanged` | integer | 1 when the copy merged into holds it already |
| `activity` | integer | The newest activity entry the row is merged as of |

## `merge_seen`

How far a branch's kept diff (`merge_diff`) has followed what the copy it merges into wrote
since the branch was made, in the branch's own database: a unit both wrote is merged again,
and each look reads only what was written past this. One row.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Always 1 |
| `activity` | integer | That copy's newest activity entry whose units are merged again |
| `unit` | text | The last of that entry's units merged again |

## `internal_records`

What a plugin keeps for itself and nobody edits (carts, reservations, stock movements,
logs), one JSON document per row, in collections the plugin declares
(`internal_records`). Never content: no statuses, drafts, revisions or search. Every read
and write is held to one plugin, one app and one collection: from a plugin's code, its own
and the request's app; with no plugin running, an administrator names them. Up to 64 KiB
per document.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Record id |
| `plugin` | text | Whose: the plugin that keeps it |
| `app` | text | The app it belongs to (`app.zon`'s `.name`); empty for the project's own |
| `kind` | text | The collection, as the plugin declares it |
| `document` | text | The record, a JSON object |
| `version` | integer | Bumped on every write; `expected_version` refuses a stale one |
| `created_at`, `updated_at` | integer | Timestamps |

Indexes: `internal_records_scope (plugin, app, kind, created_at)`: a collection's records,
newest first; `internal_records_walk (plugin, app, kind, id)`: a walk over a whole
collection, each page found from where the last ended.

## `internal_record_values`

The fields an internal record is found by: each field its collection declares as indexed
that the record holds as text, an integer or a flag, kept as text (`42`, `true`). Written
with the record; deleting the record deletes them.

| Column | Type | Meaning |
|---|---|---|
| `record` | text, references `internal_records` | The record; cascades on delete |
| `field` | text | The indexed field |
| `value` | text | Its value, as text |

Primary key `(record, field)`. Indexes: `internal_record_values_lookup (field, value,
record)`: the records whose field holds a value.

## `sign_on_tokens`

Sign-on tokens already redeemed (`sign_on.redeem`), so each works once. A row
lives until the token's own expiry; after that the token is refused by its date
and the row is removed.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | The token's `jti`, as the issuer set it |
| `expires_at` | integer | The token's expiry, Unix milliseconds |

## `sign_in_codes`

One-time sign-in links and codes core made for a provider (`/auth/<provider>`, or
`identity.sign_in_link`). Only the code's hash is stored; the person holds the code. A
code works once, from any browser, until it expires (15 minutes); using it removes the
row, and rows past their expiry are removed as others are made.

| Column | Type | Meaning |
|---|---|---|
| `code_hash` | blob, primary key | SHA-256 of the code |
| `provider` | text | The provider it signs in with |
| `value` | text | What the person typed (an email, a number), or what the plugin named |
| `asked` | integer | 1 when the person asked for it: using it takes a click on a page of ours first |
| `expires_at` | integer | When it stops working, Unix milliseconds |

Index: `sign_in_codes_expires_at (expires_at)`.

## `devices`

Devices a person let act for their account: an agent, a CLI on another machine. The
device holds `id.secret`; only the hash of the secret is stored. A device never expires;
revoking it keeps the row, so the activity log (`token:<id>`) can still name it. Deleting
the user removes their devices.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Device id (the public half of the token) |
| `secret_hash` | blob | SHA-256 of the secret half |
| `user_id` | text, references `users` | Whose account it acts for; cascades on delete |
| `name` | text | What the person approved it as ("An agent on Ada's laptop") |
| `scope` | text | `read`, `drafts` or `write` |
| `created_at` | integer | When it was approved |
| `last_used_at` | integer | When it last made a request, to the minute |
| `revoked_at` | integer, null | When it was revoked; null while it works |

Index: `devices_user_id (user_id, created_at)`.

## `device_requests`

Devices waiting for a person to approve them (`device.start`), until they collect their
token (`device.poll`) or ten minutes pass. The device holds the device code; only its hash
is stored. The person types the user code. An MCP client's request (`/oauth/authorize`)
also keeps the client and its PKCE challenge; once approved, its key becomes the hash of
the code the client is sent back with, traded only with the verifier (`/oauth/token`).

| Column | Type | Meaning |
|---|---|---|
| `code_hash` | blob, primary key | SHA-256 of the device code |
| `user_code` | text, unique | `WXYZ-1234`, what the person types or follows |
| `name` | text | The name the device asked for |
| `scope` | text | The scope asked for, then the one approved |
| `state` | text | `pending`, `approved` or `denied` |
| `user_id` | text, references `users`, null | Who approved or denied it |
| `expires_at` | integer | When the request lapses, Unix milliseconds |
| `created_at` | integer | When the device asked |
| `client_id` | text | An MCP client's id (its name and return addresses), empty for a device's own request |
| `redirect_uri` | text | Where the client is sent back, one it registered |
| `code_challenge` | text | The client's PKCE challenge (S256) |
| `client_state` | text | The client's `state`, sent back with the code |

Index: `device_requests_expires_at (expires_at)`.

## `identities`

Who a sign-in provider says an account is (`identity.sign_in`, `identity.link`).
An account may hold up to 16, a provider's user belongs to one account. Deleting
a user removes their rows. The account is keyed on the provider and its id,
never on the email, which is only what the provider last said.

| Column | Type | Meaning |
|---|---|---|
| `provider` | text | The provider's name, as its plugin declares it (`github`) |
| `provider_id` | text | The provider's stable id for the person |
| `user_id` | text, references `users` | Whose identity; cascades on delete |
| `email` | text, nullable | The email the provider last reported |
| `created_at` | integer | When it was linked |
| `last_used_at` | integer | The last sign-in through it |

Primary key `(provider, provider_id)`; index `identities_user_id` on `user_id`.

## `sandboxed_plugins`

The installed plugins added to the project, one row each: whether it runs, what the
administrator granted and denied, which content it may reach, a newer version waiting to
be applied, and the version the last update replaced, kept to roll back to. Each module
is a file on the data drive named by its hash (`plugins/<hash>.wasm` beside the
database), swept once no row names it; the manifests are kept here as the modules
carried them, so listing plugins never reads a module. Reloading, updating or waking a
project reads this table again. See [Plugins](../plugins.md#installed-plugins-dlp).

| Column | Type | Meaning |
|---|---|---|
| `name` | text, primary key | The plugin's name, from its manifest |
| `version`, `hash`, `manifest` | text | The current version: its version, the SHA-256 of its module, its manifest as JSON |
| `enabled` | integer | 1 while it runs; 0 when added and not yet enabled, or disabled |
| `granted` | text | The permission keys granted, as a JSON array; kept while it is disabled |
| `denied` | text | The keys an administrator refused, as a JSON array |
| `grants` | text | JSON list, one per permission key: `{"key","records","taxonomies","domains","drafts","private","internal","publish"}`, the flags as an administrator left them (never more than asked) and `http.fetch`'s domains as they listed them; a key with none stored holds its flags and domains as asked |
| `next_version`, `next_hash`, `next_manifest` | text, nullable | A newer module uploaded for it, waiting to be applied |
| `previous_version`, `previous_hash`, `previous_manifest` | text, nullable | The version the last update replaced |
| `installed_at`, `updated_at` | integer | Timestamps; the same while the plugin was added and never enabled, as every later write sets a later `updated_at` |

## `content_types`

Content types are data: the schemas of records. The full definition (kind and
fields included) is stored as JSON in `definition`; a few properties are also
columns for listing. A type's id is derived from its handle (SHA-256, first 24
hex characters), so a type declared in code has the same id in every database.
Types created through `content_type create` and types declared by plugins
(`publr.record.define` in the plugin's `.records`, applied by `SDK.bootstrap` when the
database opens) live side by side in this table.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Type id, from the handle |
| `handle` | text, unique | Machine name (`post`) |
| `name` | text | Display name |
| `icon` | text | Icon name for the admin |
| `public` | integer | `1` if anonymous callers may read its live records |
| `system` | integer | `1` when a plugin owns the type (`owner` in the definition names it): its declared fields are locked, fields added by hand on top are kept across redeclarations |
| `editor` | text | How its records are edited: `form` (the default) or `visual` |
| `editor_config` | text | The editor's configuration as JSON: `{"field": …}`, the rich text field a visual type writes |
| `definition` | text | The complete definition as JSON (source of truth) |
| `created_at`, `updated_at` | integer | Timestamps |

## `records`

One row per record: identity, status and the columns every list needs. A
record's field values live in `record_values`, not here; the title shown in
lists is the value of the type's `title_field`, joined in. `version` grows on
every write and status change and is the optimistic-concurrency token.
Deleting a type deletes its records; deleting a record deletes its values.

Two axes: `status` is publication (`draft`, `published`, `archived`,
`trashed`; moved by transitions; `trashed_from` keeps the status a trashed record had,
for `restore`), `changed` is editing: `1` while a live
record has edits parked in its `pending` slot, whatever the status. Unpublish,
archive and delete leave `changed` and the pending copy alone.

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Record id |
| `type_id` | text, references `content_types` | Its type; cascades on delete |
| `status` | text | A status id from the registry (`draft`, `published`, ...) |
| `changed` | integer | `1` when a pending copy holds unpublished edits |
| `version` | integer | Version, starts at 1 |
| `created_at`, `updated_at` | integer | Timestamps |
| `created_by` | text, nullable | The user who created it (a fact, not a byline) |
| `updated_by` | text, nullable | The user of the last save or transition |
| `app` | text, nullable | A design record's app (template, part, pattern, moodboard card), by the `.name` in its `app.zon`; null for every other record, which lives where its type does |
| `trashed_from` | text | The status a record in the trash had before it, where `restore` takes it back (a live one goes where records start); empty otherwise |
| `requested` | text | A transition asked for by someone who may not publish (`publish`, `archive`, `destroy`), waiting for someone who may; empty otherwise. Cleared when the status changes, the changes are published or discarded, or it is declined |
| `requested_by` | text, nullable | The user who asked |

Indexes: `records_by_id (type_id, id)`, and `records_by_created` and
`records_by_updated` on each timestamp as a query orders its text (the second, the ones with
milliseconds before the one without, the milliseconds, then id), so a page in id, created or
updated order is a walk; `records_list (type_id, status, updated_at, id)` and `records_made
(type_id, status, created_at, id)`, which lists walk; `records_changed (type_id, updated_at)
WHERE changed = 1`; `records_app (app, updated_at)`.

## `access`

Who a record or a file is open to beyond its type's default, one row per record and who. A
record with rows of its own is open by those alone; one with none follows its type's default
(`public`, or the `access` list in its definition). Only a row whose status is live opens
anything (core's: `active`); time and lifecycle move statuses, the read never looks at a
clock. Deleting the record removes its rows.

| Column | Type | Meaning |
|---|---|---|
| `id` | text | The row's id |
| `target` | text, references `records` | The record or file; cascades on delete |
| `who` | text | `anyone`, `signed_in`, `role:<name>`, `person:<user id>`, `rule:<plugin>.<rule>` or a plugin's key `<plugin>:<key>` |
| `status` | text | `scheduled`, `active`, `suspended`, `expired`, `revoked`, or a plugin's |
| `created_at` | integer | When the row was made, ms |
| `updated_at` | integer | When its status last moved, ms |

Unique `(target, who)`: one row per record and who, its status changed in place. Index
`access_who (who, status)`: one person's or role's rows.

## `type_access`

Who each content type is open to by default: its definition's `access` list as rows, kept by
triggers on `content_types` whenever a definition is written. A read finds a type's default
here, by index, instead of reading the definition for each record.

| Column | Type | Meaning |
|---|---|---|
| `type_id` | text, references `content_types` | The type; cascades on delete |
| `who` | text | One entry of its `access` list (`role:member`, `field:owner`, `rule:<name>`) |

## `access_by_type`

Who the records of each type name in rows of their own (`access`), and how many rows name
each: whether any record of a type has its own, and who they are, known without reading
them. Kept by triggers on `access` and `records`, never written by Zig.

| Column | Type | Meaning |
|---|---|---|
| `type_id` | text | The type |
| `who` | text | Who the rows name, as in `access` |
| `n` | integer | How many rows; one without any is removed |

Primary key `(type_id, who)`, without rowid.

## `access_answers`

What a plugin's static rule answered about a record: whether it opens it to every visitor.
Kept so reads and builds ask the plugin only about records it has not answered; all of a
rule's answers go when its plugin says they changed (`access.rule_changed`), and the pages
that read records it opens are drawn again. Deleting the record removes its answers.

| Column | Type | Meaning |
|---|---|---|
| `rule` | text | The rule, `<plugin>.<rule>` |
| `target` | text, references `records` | The record or file; cascades on delete |
| `open` | integer | 1: the rule opens it; 0: it does not |
| `answered_at` | integer | When the plugin answered, ms |

Primary key `(rule, target)`.

## `record_values`

Every field value of every record, one row per value, under a slot. There is
no JSON document in the database; reads assemble one from these rows, and
every scalar field of the live slot is filterable and sortable through the
index.

A slot is a named copy of the document. The core uses `live` (what everyone
reads) and `pending` (edits parked on a live record, promoted to `live` by
`record publish`, dropped by `record discard_changes`); a plugin may keep its
own (`release:<id>`) and promote it the same way. Only `live` is indexed:
filters, sorting, slug uniqueness, referrers and delivery search never see
other slots; `record get --slot` reads one explicitly (previews).

| Column | Type | Meaning |
|---|---|---|
| `record` | text, references `records` | The record; cascades on delete |
| `slot` | text | Which copy: `live`, `pending`, or a plugin's own |
| `type_id` | text | The record's type (a copy of `records.type_id`, so filters hit the index without a join) |
| `field` | text | Dotted path to the leaf field (`title`, `seo.description`, `faq.question`) |
| `ordinal` | integer | Position inside the nearest repeated ancestor (many reference, repeater item); `0` otherwise |
| `kind` | text | Storage kind, from the field kind: `int` (integer, datetime ms, boolean `0`/`1`), `real` (number), `text` (string, slug, email, url, select), `ref` (reference and image target ids), `long` (text, richtext) |
| `value` | any | The value in the storage class its kind requires (a `CHECK` enforces it) |

Primary key `(record, slot, field, ordinal)`. Indexes: `record_values_lookup
(type_id, field, value, record) WHERE slot = 'live' AND kind <> 'long'` makes
every scalar field filterable and sortable and answers uniqueness probes
(slugs); `record_values_referrers (value) WHERE slot = 'live' AND kind = 'ref'`
answers "who points at this id" (`record referrers`). Long text is stored in the same table but kept
out of both indexes. Uniqueness within a type (a slug) is checked by the
write inside its transaction through the lookup index.

A field path starting with `~` is no field's: `<field>~lookup` holds a sealed field's keyed
fingerprint, and a record sealed in its sender's browser keeps `~sealed` (its sealed fields,
base64, `long`) and `~holder` (the key it needs, hex, `text`, so the lookup index finds a
key's records) beside its title (`store/sealed_records.zig`). Writing such a record again
keeps both as they came.

## `record_counts`

How many records each type has, and how many live values each of its fields has: kept by
triggers on `records` and `record_values`, never written by Zig. A list in a field's order
reads it to know whether any record lacks the field: when the type's count (`field = ''`) and
the field's count are the same, none does, and the page is read from the values index alone,
however many records the type has (`store/documents/list.zig`, `list_walked`).

| Column | Type | Meaning |
|---|---|---|
| `type_id` | text | The type |
| `field` | text | `''` for the type's records; a field's name for its live values (ordinal 0). References, long text and fields inside groups are not counted: no query orders by them |
| `n` | integer | How many |

Primary key `(type_id, field)`, without rowid.

## `record_empties`

The records without a live value in a field some record of their type has had one in: a list
in a field's order reads the ones without it here, however few they are among the rest
(`store/documents/list.zig`, `list_missing`). Kept by the triggers of `record_counts`, never
written by Zig; a field removed from its type is forgotten in both.

| Column | Type | Meaning |
|---|---|---|
| `type_id` | text | The type |
| `field` | text | The field, as in `record_counts`; not one of a language or another dimension |
| `status` | text | The record's status |
| `record` | text | The record |

Primary key `(type_id, field, status, record)`, without rowid.

## `record_statuses`

How many records each type has in each status: kept by triggers on `records`, never written
by Zig. A list without any other condition is counted from it, and a list across types walks
only the statuses some record is in (`store/documents/list.zig`, `times_first`).

| Column | Type | Meaning |
|---|---|---|
| `type_id` | text | The type |
| `status` | text | The status |
| `n` | integer | How many; a status no record is in any more stays, at 0 |

Primary key `(type_id, status)`, without rowid.

## `record_search`

The text of fields marked `searchable`, one row per value, replaced for a record on
every save and found by its record (`record_search_record`). Triggers keep
`record_search_index`, the FTS5 index over it, which `record list --search` matches
against. Replacing one record's text costs the same however much text the site holds.

| Column | Meaning |
|---|---|
| `id` | What the full-text index knows the text by; never used twice |
| `text` | The indexed text |
| `record`, `slot`, `type_id`, `field` | Unindexed identifiers; delivery search matches `slot = 'live'` |

## `record_search_index`

The FTS5 index over `record_search.text`, which holds no copy of the text itself
(`content='record_search'`). Triggers on `record_search` keep it; nothing writes to it directly.

## `internal_record_counts`

How many internal records each collection holds (`field = ''`), and how many hold each value
of each indexed field: what `plugin_data`'s counts read, one row each. Kept by triggers on
`internal_records` and `internal_record_values`, never written by Zig.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind` | text | The collection, as in `internal_records` |
| `field` | text | `''` for the whole collection; an indexed field |
| `value` | text | The value held; `''` for the whole collection |
| `n` | integer | How many; a row without any is removed |

Primary key `(field, plugin, app, kind, value)`, without rowid: the collections stand first.

## `internal_record_fields`

Every single value an internal record holds at the top of its document (a number, a text up
to 256 characters, a yes or no), in the order a query gives them: what a plugin's query finds
and orders its records by, so it reads only the ones it asks for. Kept by triggers on
`internal_records`, never written by Zig.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind` | text | The collection, as in `internal_records` |
| `field` | text | The field |
| `rank` | integer | 0 a number, 1 a text, 2 a yes or no: the order a query puts kinds in |
| `value` | any | The value |
| `record` | text | The record |

Primary key `(plugin, app, kind, field, rank, value, record)`, without rowid.

## `internal_field_counts`

How many records of a collection hold a single value of each field, and how many one too long
to be kept in order (`long`): whether any lacks it, known without reading them. Kept by the
same triggers.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind`, `field` | text | The field, as above |
| `long` | integer | 1: texts over 256 characters |
| `n` | integer | How many |

Primary key `(plugin, app, kind, field, long)`, without rowid.

## `internal_record_empties`

The internal records without a single value in a field some record of their collection has had
one in: where an order by the field reads them. Kept by the triggers of
`internal_record_fields`, never written by Zig.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind`, `field` | text | The field, as above |
| `record` | text | The record |

Primary key `(plugin, app, kind, field, record)`, without rowid.

## `internal_sums`

The sums kept of a collection's whole numbers (`internal.sum`, a plugin's `.sum("path")`): a
row is added the first time one is asked for over more than 200 records
(`store/internal_records.zig`, `sum`), at most 16 a collection. A trigger adds its totals up
then; the ones on `internal_records` and `internal_record_values` keep them.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind` | text | The collection, as in `internal_records` |
| `field` | text | `''` for every record; an indexed field, for a total of each value |
| `path` | text | Which number, `$.priced.total` |

Primary key `(plugin, app, kind, field, path)`, without rowid.

## `internal_sum_totals`

The totals of `internal_sums`, in two parts so that no number added runs over 64 bits.

| Column | Type | Meaning |
|---|---|---|
| `plugin`, `app`, `kind`, `field`, `path` | text | The sum, as above |
| `value` | text | The indexed field's value; `''` for every record |
| `high`, `low` | integer | The total is `high` times 2^32 and `low` |

Primary key `(plugin, app, kind, field, path, value)`, without rowid.

## `snapshots`

Frozen, read-only copies of a record's document, numbered per record. The
other storage shape: records are queryable content, snapshots are a sealed
archive, so the document is stored whole as JSON here (never queried by
field, never edited, may number in the millions: one row each, no index load
on content). The core takes one of kind `revision` whenever a live document
is replaced (a draft save, a publish of pending edits); plugins take their
own kinds (`snapshot take`). Restore is a normal `record save` of the stored
document. `snapshot prune` keeps the newest N of a kind; purging a record
removes its snapshots.

| Column | Type | Meaning |
|---|---|---|
| `record` | text | The record it is a copy of |
| `seq` | integer | Sequence within the record, from 1 |
| `kind` | text | Why it exists: `revision`, or a plugin's name for it |
| `at` | integer | When it was taken |
| `by` | text, nullable | The acting user |
| `document` | text | The frozen document as JSON |

Primary key `(record, seq)`; index `snapshots_kind (record, kind, seq)`.

## `activity`

What was done: one row per top-level write that completed, appended in the write's own
transaction (a rolled-back write leaves none). The calls it set off inside are listed in
it, not rows of their own. Append-only: triggers refuse every `UPDATE` and `DELETE`, so a
rollback, revert or merge in Cloud is a row of its own, never a change to these. Kept
forever; no index beyond the id, which is the order things happened. Inputs are stored
with secrets masked (`model/secret.zig`). Read with `activity list`.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Increasing: the order things happened |
| `at` | integer | When, milliseconds |
| `actor` | text | A user id, `system`, `anonymous`, `plugin:<name>`, `token:<id>` |
| `app` | text | The app it came through, empty for none |
| `operation` | text | `plugin.disable`, `record.save` |
| `input` | text | The input as JSON, secrets replaced by `•` |
| `units` | text | JSON array of what it changed: `record:<id>`, `plugin:<name>` |
| `calls` | text | JSON array of the operations it set off inside, in order |

Triggers `activity_kept`, `activity_never_removed`.

## `errors`

What was refused or failed: one row per top-level call that was denied, given invalid
input, refused (a dependency, a contract) or failed, reads included. Written after the
call's rollback, in a transaction of its own. Append-only and kept forever like
`activity`. Read with `errors list`.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Increasing: the order things happened |
| `at` | integer | When, milliseconds |
| `actor` | text | Who called, as in `activity` |
| `app` | text | The app it came through, empty for none |
| `operation` | text | The top-level operation |
| `input` | text | The input as JSON, secrets replaced by `•` |
| `calls` | text | JSON array of the operations it set off inside before failing |
| `error` | text | The error's name: `Denied`, `Invalid`, `Failed`; `Logged` for a call that answered but whose plugin logged an `.err` line |
| `message` | text | What went wrong, in words, when there is a message |
| `failed_in` | text | The inner operation the failure came from; empty when its own |

Triggers `errors_kept`, `errors_never_removed`.

## `plugin_log`

What plugins logged with `ctx.log`: one row per line, at most 100 a call. Written with the
call's `activity` row inside its transaction, with its `errors` row after a rollback, or
on its own when a read answered or a queued run ended. Append-only and kept forever like
`activity`. Read with `plugin log`, and under each entry of `activity list` and
`errors list`.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Increasing: the order lines were logged |
| `at` | integer | When, milliseconds |
| `plugin` | text | The plugin that logged it |
| `level` | text | `info`, `warn` or `err` |
| `line` | text | The line, up to 1 KiB |
| `call` | text | What it ran in: an operation, `job:<plugin>.<name>`, `event:<name>`, a provider's exchange `sign_in:<provider>` |
| `activity` | integer | The `activity` row it went with; 0 for none |
| `error` | integer | The `errors` row it went with; 0 for none |

Indexes `plugin_log_by_plugin`, `plugin_log_by_activity`, `plugin_log_by_error`. Triggers
`plugin_log_kept`, `plugin_log_never_removed`.

## `taxonomies`

The schemas of terms, exactly as `content_types` are the schemas of records:
same columns, same JSON definition (a content type definition with
`hierarchical` set when terms may have a parent), same derived id. A
taxonomy is enabled on a content type by giving the type a field of kind
`terms` that names the taxonomy; see [Content](../content.md).

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Taxonomy id, from the handle |
| `handle` | text, unique | Machine name (`topics`) |
| `name` | text | Display name |
| `icon` | text | Icon name for the admin |
| `public` | integer | `1` if anonymous callers may read its live terms |
| `system` | integer | `1` when a plugin owns the taxonomy |
| `editor` | text | How its records are edited: `form` (the default) or `visual` |
| `editor_config` | text | The editor's configuration as JSON: `{"field": …}`, the rich text field a visual type writes |
| `definition` | text | The complete definition as JSON (source of truth) |
| `created_at`, `updated_at` | integer | Timestamps |

## `terms`

One row per term: `records` for the term domain, with one column more, the
parent. A term belongs to exactly one taxonomy; its title and slug are field
values in `term_values`, joined in by the lists. The same lifecycle as a
record: status, pending edits (`changed`), version, revisions in `snapshots`
(ids are unique across both domains, so they share the snapshot table).

| Column | Type | Meaning |
|---|---|---|
| `id` | text, primary key | Term id |
| `type_id` | text, references `taxonomies` | Its taxonomy; cascades on delete |
| `parent_id` | text, nullable, references `terms` | The parent term in the same taxonomy (hierarchical taxonomies); a term with children cannot be purged |
| `status` | text | A status id from the registry |
| `changed` | integer | `1` when a pending copy holds unpublished edits |
| `version` | integer | Version, starts at 1 |
| `created_at`, `updated_at` | integer | Timestamps |
| `created_by`, `updated_by` | text, nullable | The acting users |
| `app` | text, nullable | Always null: a term lives where its taxonomy does |
| `trashed_from` | text | As on `records`: the status a term in the trash had |
| `requested`, `requested_by` | text | As on `records`: a transition waiting for someone who may publish, and who asked |

Indexes: `terms_list (type_id, status, updated_at)`; `terms_changed (type_id,
updated_at) WHERE changed = 1`; `terms_parent (parent_id)`.

## `term_values`

`record_values` for terms: the same columns, indexes and slot rules, over
`terms`. The `record` column holds the term id and `type_id` the taxonomy
id; the names are those of the shared store.

## `term_search`

`record_search` for terms: the text of searchable term values.

## `term_search_index`

The FTS5 index over `term_search.text`, which holds no copy of the text itself
(`content='term_search'`). Triggers on `term_search` keep it; nothing writes to it directly.

## `user_values`

`record_values` for users: the same columns, indexes and slot rules, over
`users`. Every account has at most one document, in the `live` slot under the
type id `user`, holding the values of its custom fields; each custom field
group that applies to the account is one top-level group in that document,
so a field's path is `<group handle>.<field name>` (`basic.bio`). Deleting
the account cascades to its rows.

## `user_search`

`record_search` for users: the text of searchable user values.

## `user_search_index`

The FTS5 index over `user_search.text`, which holds no copy of the text itself
(`content='user_search'`). Triggers on `user_search` keep it; nothing writes to it directly.

## `record_terms`

Which terms a record is assigned to, per slot and per `terms` field. The
editor's explicit selections are also stored as `ref` values in
`record_values` (so a document assembles and referrers resolve as for any
reference); this table is the membership index the lists filter on. It holds
every selected term **and every ancestor** of it, up to the root: a record
assigned to `A > B > C` is a member of A, B and C, so filtering by A finds
it. `explicit` marks the terms the editor chose; the rest are there because a
descendant was. Rows are rewritten with the values on every save, promoted
with the slot on publish, and rebuilt for the affected records when a term
is moved under another parent.

| Column | Type | Meaning |
|---|---|---|
| `record` | text, references `records` | The record; cascades on delete |
| `slot` | text | Which copy: `live`, `pending`, or a plugin's own |
| `field` | text | The `terms` field of the record's type |
| `term` | text, references `terms` | The term; cascades on delete |
| `ordinal` | integer | Position among the explicit selections; `0` for an ancestor |
| `explicit` | integer | `1` when selected, `0` when included as an ancestor |

Primary key `(record, slot, field, term)`; index `record_terms_reverse (term,
slot, record)` answers "which records are in this term".

## `media`

The facts of each file in the media library, one row per record of the `media`
type: what only the library writes. What people write about a file (title, alt
text, caption, credit, focal point) is the record's document, and its folder and
tags are its `media_folders` and `media_tags` terms. The bytes are kept outside
the database under `storage_key`.

| Column | Type | Meaning |
|---|---|---|
| `record` | text, references `records` | The file's record; cascades on delete |
| `filename` | text | The name it was uploaded with, or had in the media folder |
| `mime_type` | text | What it is, decided by its extension and checked against its bytes |
| `size` | integer | Bytes |
| `width`, `height` | integer, nullable | Pixels, for images stb reads |
| `storage_key` | text, unique | Where the bytes are: `YYYY/MM/<stem>-<random>.<ext>`, or the path a file put into the media folder by hand already had |
| `hash` | text | SHA-256 of the bytes, hex |
| `private` | integer | `1`: served only to signed-in users, never cached by others |
| `created_at` | integer | Upload time, ms |
| `unreviewed` | integer | `1`: taken in from the media folder by `media sync`; `0` once someone changes the file |
| `missing` | integer | `1`: the last `media sync` found its bytes gone from the media folder |
| `sender` | text | The signed-in visitor who sent it (they open it too); empty otherwise |
| `vault` | text | The vault its bytes are sealed in (`system`, `jobs.confidential`); empty in clear |
| `holder` | text | Which key opens it: the first 16 bytes of the key's SHA-256, hex; empty in clear |

Index `media_created (created_at, record)` serves the newest-first list;
`media_hash (hash)` finds an upload of the same bytes; `media_holder (holder)`, partial,
lists a key holder's sealed files; `media_large (size, record)`, partial (10 MiB or more), lists
Health's large images, largest first.

## `deps_edges`, `deps_artifacts`, `deps_pending`, `deps_changes`, `deps_published`, `deps_values`, `deps_value_keys`, `deps_meta`

The dependency index, owned by the `publr_deps` library and created by it in
the same database (`Server.init` opens it), shared by every app. `deps_edges (artifact,
key)` is what
every built page or fragment read; `deps_artifacts (artifact, hash)` the hash
of its last bytes, so an unchanged rebuild writes nothing; `deps_pending
(key, batch)` the changed keys waiting to be planned, `batch` 0 while
collecting; `deps_changes (revision, key)` the keys each change raised, by revision;
`deps_published (revision, name)` what each build published, by revision: an artifact
whose bytes changed or that went away, or an app's name after its files changed, which a
CDN in front purges (both logs keep their last 10,000 revisions); `deps_values (value,
revision, until_ms, stamp)` each computed field's value of an internal record
(`computed:<plugin>/<kind>/<id>/<field>`), the revision it was worked out at, when it stops
holding, and a hash of the code and modifiers that made it, and `deps_value_keys (value,
key)` what it read: it is fresh while none of those keys changed after that revision
(`deps_changes_by_key` finds them); `deps_meta (name,
value)` the batch counter, both logs' revisions and floors, and the time of the last
change. Keys are `record:<id>`, `type:<handle>`, `records`,
`internal:<plugin>/<kind>/<id>`, `internal:<plugin>/<kind>` (a list of the whole
collection), `internal:<plugin>/<kind>/<field>=<value>` (a list by an indexed value, raised
for the old and new value of each write), `internal:<plugin>/<kind>/*`,
`template:<app>/<path>` and `asset:<app>`; artifacts are an app and a URL inside it
(`www:/posts/hello`, `www:/_islands/latest-posts`). See [Apps](../apps.md).

## `job_queue`

The jobs plugins queued (see [Plugin API](../plugin-api.md)): the `plugin` and the job's
`name`, its `input` as JSON, and `due_at`, when it may run. A write queues them in its own
transaction, so a write rolled back queues nothing. The server's worker process runs a job
once `due_at` has come and removes it when it is done. A job that fails waits again: `attempts` counts the
runs, and each failure moves `due_at` later, from a minute doubling up to a day. After the
last attempt `state` is `failed` and `problem` says why; the row stays for the plugin's
page. Each `on` hook's run is a job too, queued in the write that emitted the event, as
its plugin's (`core` for core's own) under `on:<event>` (`#2` for the plugin's second hook
on it), the event's payload as `input`; one whose payload is over 64 KiB is kept failed
without a run. `claimed_until` holds a job while it runs: a run lost to a crash is taken up again
once it passes. `queued_at` is when it was queued. `timeout_at` is when a run a page waits
on is cancelled unfinished, retries included (30 seconds; 0 for every other run). `ticket`
names the `job_answers` row its result is kept in, for a job that returns a value; empty
otherwise. `work` is the run of background work a job declared with `.work` reports to
(started when it is queued, or when one on a `.schedule` runs); 0 otherwise. `fetched` holds
the stubbed outside answers a test site's `job.run --fetched` gave one run (a JSON list of
address, status and body): its `http.fetch` answers from them, never the network; empty for
every other run. Indexed on `(state,
due_at)`, the read each pass makes.

## `job_answers`

What a job that returns a value returned: its result. One row per `ticket`. For a template's
`call` in a dynamic island the ticket is a hash of the app, the visitor, the job and its input,
so a page drawn again, or reloaded, finds the same run; `timeout_at` is when an unfinished one
fails, and the row goes a minute after it; a hard refresh (`Cache-Control: no-cache`) removes a
settled one, so its job runs again. For a plugin's own runs (`ctx.queue`, a `.schedule`) the
ticket is a hash of the plugin, the job and its input, `timeout_at` is 0, and the row stays
until the same job and input is queued again (back to `pending`) or taken back
(`ctx.dequeue`, while `pending`). `state` is `pending` until a run ends, then `answered` with
`answer` (JSON) or `failed` with `error`. `asked_at` is when the run was asked for.

## `scheduled_changes`

What someone scheduled for a record (`record.transition_at`), any number per record, each its
own row (`id`): the record (`record_id`, gone with it), the transition's name (`transition`),
and for a live record's changes published, the fields they change (`changes`, a JSON object
of each key and its value, null for one emptied; empty for a plain transition) and what the
record holds back once they are (`held_back`, null when that does not change); when
(`due_at`), who scheduled it (`scheduled_by`, an account id) and when they did
(`scheduled_at`). The server's worker makes it once `due_at` has come, as that person with
their rights then: the transition, or `record.publish` with the changes, laid over what is
live then. Made, the row goes; refused, it stays with `state` `failed` and why (`problem`),
never tried again. Indexed by state and due time, and by record and due time.

## `webhook_deliveries`

What other servers sent to plugins' webhooks (`/_webhooks/<plugin>.<name>`): the plugin and
webhook (`plugin`, `name`), the sender's own id for it (`delivery_id`, empty when the webhook
names none; a verified one is kept once, a repeat dropped), when it came (`received_at`), the
address it came from (`sender`), whether its signature held (`verified`), the body and headers
as they came (empty when refused), and how it ended (`result`: `waiting`, `ran`, `failed`,
`refused`, `unreadable`), with why (`problem`) and what its queued run logged (`lines`).
Indexed by plugin, and by plugin, name and delivery id.

## `background_work`

Each run of work done away from a request (pages rebuilt after a change, a plugin's import):
what it does (`label`), what started it (`cause`), the plugin that runs it (`owner`, empty
for core), whom its notification is for (`for_person`: the person whose call started it;
empty, the administrators), `state` (`running`, `done`, `failed`, or `stopped` when newer
work took its place or its plugin was turned off), how far it got (`done` of `total`, 0
while not known), how many items failed (`failed`), `started_at`, `updated_at` and
`finished_at` (0 while running). The newest 1,000 are kept. Indexed by state. A job
declared with `.work` keeps its run in `job_queue.work`.

## `background_work_failures`

A run's failed items (`work`, removed with it): what failed (`item`: a page's address, a
row) and why (`reason`), up to 200 a run. Indexed by run.

## `notifications`

What a plugin or core tells the people in the admin, under the bell beside the runs of
background work: the sender (`owner`, empty for core), `title`, `text`, where it leads
(`link`: a path on the site or an https address), whom it is for (`for_person` an account,
`for_role` a role, both empty for everyone in the admin) and `created_at`. Written in the
transaction of what it tells of. The newest 1,000 are kept. Who read up to when is each
person's setting `notifications.read_at.<user id>`: what came, started or ended later is
unread.

## `ledger_accounts`

The double-entry ledger's accounts ([Plugin API](../plugin-api.md#the-ledger)): each counts
one unit for the plugin that opened it (`owner`), under one of its declared names (`name`),
for a holder (`holder_kind` `record` or `person`, `holder` its id; both empty for none) or a
`key`, in a `unit` (an ISO 4217 code, `<plugin>.<unit>`, either maybe `/<record id>`). `kind`
and `limit_kept` come from the name's declaration. The four totals (`debits_posted`,
`credits_posted`, `debits_pending`, `credits_pending`) change in place in the write that
moves them, and only then; `closed` refuses transfers. Never removed. Unique on owner, name,
holder, key and unit: opening again answers the account. Indexed by holder, and by unit and
owner.

## `ledger_transfers`

Every transfer, never changed or removed: its `maker` and the maker's own id (`maker_id`,
unique per maker with `leg`, 1 for a conversion's second leg; empty for a hold's post, void
or expiry), the plugin it was `made_for` when another's account was handed over, `action`
(`transfer`, `hold`, `post`, `void`, `expire`, `reverse`, `convert`), the `debit` and
`credit` accounts, `unit`, `amount` (positive, in the unit's smallest step), `reason`, the
`hold` a post, void or expiry settles (unique: a hold settles once), what it `reverses`, a
conversion's other leg (`pair`), `rate` (millionths) and `source`, the first transfer of its
`chain`, what it is `about` and a finer `detail` (record ids), its `author`, a hold's
`expires_at`, `happened_at` and `posted_at`, and each account's posted balance after it
(`debit_after`, `credit_after`), which answers a balance as of a time. Indexed by debit and
by credit (an account's history), about, detail, reverses, and maker with its id.

## Coming with later gates

API token tables come with the tokens gate. A built-in plugin that truly needs its own table names it
`<plugin>_<table>` and creates it with `host.table` in `.extend` when the database opens;
the default, for every plugin, is a declared content type.

Custom-field schemas use `field_groups` with scope `custom_fields` and the group handle as owner.
Each stores its name, fields and location rules with a private component shape. No corresponding `content_types` or `records` rows are created. Settings
sections continue to use `content_types.kind = settings` and their existing singleton records.

The built-in Website definition (`handle = website`, `kind = settings`, owner `publr`) stores the
homepage's fields in the singleton's `record_values`, using the normal live/pending slots. Site
rendering depends on `type:website`, so publishing settings uses normal record invalidation.

## `field_groups`

The shared field schema for a content type, taxonomy, settings section, component,
user or media destination. `scope` names the owner domain and `owner` identifies it;
together they form the primary key. `definition` stores the fields and group options
as JSON. Document values stay with their owning entity.

Schema writes update the owner and its field group in one transaction. A one-time transaction
on database open moves existing inline fields and legacy custom-field settings into this table;
record values and owner IDs are preserved. The API still returns a complete definition with fields.

## `schema_generation`

One row, raised by triggers on every write to `content_types`, `field_groups`,
`taxonomies`, `settings` and `sandboxed_plugins`, whichever process makes it. A process that
keeps decoded definitions from request to request reads them again only when it changed.

| Column | Type | Meaning |
|---|---|---|
| `id` | integer | Always 1 |
| `n` | integer | The generation |

## `activity_units`

Each activity entry's units as rows, filled by a trigger as the entry is written: a filter
by unit reads this index, never every entry's `units` list.

| Column | Type | Meaning |
|---|---|---|
| `unit` | text | One unit the entry names |
| `activity` | integer, references `activity` | The entry |
