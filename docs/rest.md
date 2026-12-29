# REST API

Publr speaks JSON over HTTP under `/api/`. Start the server with `publr serve`
(see [Serving](cli.md#serving)), then call it from anything that can make an
HTTP request. Signed-in browsers use a cookie; the CLI and scripts do not need
one.

## Conventions

- Requests and responses are JSON (`Content-Type: application/json`).
- Every refusal is JSON in one shape, `{ "error", "message", "problems" }`, with a
  matching status (`401` wrong credentials, `403` denied or cross-origin, `404` not found,
  `409` conflict, `422` invalid input, `429` too many calls or attempts, `503` a service it
  needs is down, or, with `Publr-Held: 1` and `Retry-After`, the site is
  [held](updates.md#holding-a-site) and nothing of the call happened: send the same one
  again). `error` is the refusal's name, `message` says it for a person,
  and `problems` names every problem at its field when the input was refused (empty
  otherwise). A failure a plugin declares answers with its own status, name and message:
  `{ "error": "Unverified", "message": "…", "problems": [] }`. Input refused by a record's
  fields or an operation's `.validate`:
  `{ "error": "Invalid", "message": "…", "problems": [ { "field": "title", "message": "required" } ] }`.
- A device token calling here calls from the API: `ctx.caller().from` is `.api`.
- An operation's tighter limit counts only untrusted callers: a site's pages and anyone
  without credentials.
- Every caller has a general rate limit: 600 calls a minute, counted per account (a
  device's account too), else per address, else per visitor (the visitor's id is the
  browser's to choose, so it counts only where no address is known); one request counts once.
  An operation may have a tighter limit of its own, for untrusted callers. Answers carry `RateLimit-Limit`,
  `RateLimit-Remaining` and `RateLimit-Reset` (seconds until the minute starts again);
  over a limit: `429` with `Retry-After`. Behind a proxy on the same machine, the caller's
  address is the last hop of `X-Forwarded-For`.
- Requests that change something must be same-origin (`Origin` or `Referer`
  matches `Host`) and, when a session cookie is present, carry the session's
  CSRF token in `X-Csrf-Token` (you get it from sign-in or `/api/auth/session`).
- Anything not listed answers `404`.

## Every operation, one rule

Every operation is reachable at `/api/<name>`, its whole name (`/api/record.list`), as the
CLI names it (`publr --help` lists them, `publr <namespace> <verb> --help` documents
each with its input and output). Read operations answer `GET` with the input as
query parameters; write operations take `POST` with the input as a JSON body.
The response body is `{ "result", "meta" }`: `result` the operation's output, what the CLI
prints, and `meta` what is about the call itself. Signed-in requests carry the session
cookie; writes also carry `X-Csrf-Token`.

```
{ "result": { "operations": [ … ] }, "meta": { "next": "record.list" } }
```

Every list in an input or an output holds at most 200 items. An operation whose list may
hold more answers a page at a time: it takes `after`, and `meta.next` is what the next
page's `after` is, empty after the last. The CLI prints every page; a client asks again
with `after` until `next` is empty. Publr's own clients read this shape through one library
each: `Publr.send(operation, input)` in the browser (`Publr.answered` with `meta`,
`Publr.pages` for every page), and `lib/api` (`publr.api_client` in plugins) in Zig.

```
GET  /api/record.list?type=post&status=published&limit=20
POST /api/record.create        {"type":"post","document":{"title":"Hello"}}
POST /api/record.transition    {"id":"…","transition":"publish"}
GET  /api/content_type.get?type=post
GET  /api/record.referrers?id=…
GET  /api/term.tree?taxonomy=topics
POST /api/term.create          {"taxonomy":"topics","document":{"name":"Engineering"},"parent":"…"}
```

A record, a list or a map in an input or an answer is the value itself (`"document":
{"title":"Hello"}`), never text holding JSON. On the command line and in a `GET`'s query a
value is written as JSON text (`--document '{"title":"Hello"}'`).

Plugins' operations appear the same way, `<plugin>.<verb>` (`POST /api/newsletter.subscribe`).
Unknown operations answer `404 { "error": "NotFound", … }`; `GET` on a write operation
answers `405`.

A read sent with `X-Publr-Follow: 1` answers what it read too: `X-Publr-Follows`, the change
log's keys joined with commas, and `X-Publr-Revision`, the log's revision before it read.
`GET /admin/live?since=<revision>&keys=<keys>` (signed in) answers
`{ "revision", "changed" }`: whether any of them changed since, never what. The admin's
plugin pages follow their reads this way.

## The apps

Everything outside `/api/`, `/admin/` and `/auth/` belongs to the app mounted where it
was asked (see [Apps](apps.md)): its subdomain, else the longest path mount. Under an
app's mount are its routes, `<mount>/_islands/<key>` and `<mount>/_islands/?keys=a,b` for
fragments, `<mount>/_app/<path>` for its stylesheet (`app.css`) and generated assets, and
its `public/` files at their own paths (`<mount>/robots.txt`). A built
page answers with an `ETag`, a rendered one with `no-store`; `X-Publr-Served` says which
(`file`, `memory`, `render`). With no app there, `/` opens the admin.

## Media

`GET /media/<key>` serves a file of the media library by its key
(`2026/10/harbour-a1b2c3.jpg`). `?w=` and `?h=` resize an image, never larger than
it is; with both, `?fit=cover` scales it until it covers them and then crops, otherwise
it crops at full size, around the file's focal point or `?fp=x,y` (percent). `?q=` is
the quality, 1 to 100 (90). A browser whose `Accept` takes WebP gets WebP. `?download=1`
answers `Content-Disposition: attachment` with the file's name, so a plain link saves it
(a link's `download` attribute skips the browser build's worker). Copies are
cached beside the originals. A public file answers `Cache-Control: public,
max-age=31536000, immutable` with an `ETag` of its hash (and the copy's suffix) and
`304` to a match; a private one is `404` to anyone not signed in and `private, no-store`
to the rest. Every answer carries a Content-Security-Policy with `sandbox`, so an SVG or
a text file opened on its own runs nothing. Files and copies of any size are sent from disk
a piece at a time, so a slow download keeps no one else waiting. When a plugin serves the
site's media from another address (the mod `media.base`, [Content](content.md)), the
addresses Publr writes point there instead; this route still answers for the files it has.

What a resized image comes as:

| File | A browser that takes WebP | Any other |
|---|---|---|
| JPEG | WebP | JPEG |
| PNG | WebP | PNG |
| WebP, BMP, ICO (its largest picture), a still GIF | WebP | PNG when it has transparent parts, else JPEG |
| AVIF | WebP, when `Accept` names AVIF too | PNG when it has transparent parts, else JPEG |
| GIF or WebP that moves | a WebP that moves | the file as it is |
| SVG | the file as it is: a drawing has no pixels to make fewer of | the same |

Of the types other than JPEG and PNG, the file as it is also answers when no copy would
be smaller (unless both `?w=` and `?h=` cut it) and when it cannot be resized: a damaged
one, one over 40 million pixels (an AVIF: 24 million), an AVIF that moves or is in HDR,
or a moving GIF or WebP over 600 frames or 100 million pixels in all its frames
together. For a JPEG or PNG those are `422` (damaged) and `413` (too large).

`POST /media/upload?filename=<name>[&folder=<id>]` adds a file to the library: the
body is the file's bytes as they are (no form, no base64), taken as they arrive and
kept in the library's uploads area until the whole file is in; then `media upload`
checks and adds it, and the answer is `201` with the file as `media list` gives it.
Signed-in only: from the admin, same origin with `X-Csrf-Token`; from a device, with its
token (`Authorization: Bearer <token>`), as `publr --site <address> media add --file <path>`
sends it. Up to 128 MiB. A file is read in part with `Range` (`206`), which is how a
browser plays a video.

`GET /admin/avatar/<md5>` is the signed-in user's Gravatar from the admin's own address:
fetched once on a thread of its own and kept beside the media cache, served after that
(a clear pixel until then, or when there is none).

## Served under a path

A project whose `--url` has a path (`https://example.com/site`) is served under it: every
route above answers at `/site/...`, and a request outside it is not the project's (404).
Every address it sends back carries the path: pages, assets, island and script requests,
redirects, and the paths its cookies are kept for.

## Health

| Route | What |
|---|---|
| `GET /api/health` | `{ "version", "echo", "caller", "sync" }`; `caller` is who you are (`anonymous`, or a user id); `sync` is where to clone, pull and push this site (`serve --sync-url`), empty for its own address |

A deprecated operation ([Changing Publr safely for updates](contributing/updates.md)) still answers, with
`Deprecation: true` and `X-Publr-Deprecated` saying since when and what to call instead.

## The CLI next to the server

| Route | What |
|---|---|
| `POST /_publr/apps/load` | from `publr apps load`, with the same key: the apps read from their folder again and swapped in; answers `{ "loaded" }` or `{ "error" }` |
| `POST /_publr/restart` | from the update process next to the server, once it swapped the binary, with the same key: the server stops at its next tick and becomes the new binary with the same arguments ([Updates](updates.md)); answers `{ "restarting": true }` |
| `POST /_publr/cli` | body `{ "args", "password" }`: a command the CLI sends the server running for its database, run as the CLI would run it; answers `{ "code", "out", "err", "out_file" }`: the output is in a file beside the database named by `out_file`, which the CLI writes out and removes (in `out` only when no file could be made); one left over 10 minutes, from a command stopped before reading it, is removed when the next is made or `serve` starts. Only with the key this run of `serve` wrote beside the database (`X-Publr-Operator`), else `403`; see [CLI](cli.md#while-a-server-runs) |

## A device elsewhere

| Route | What |
|---|---|
| `POST /api/cli` | body `{ "args" }`: a command sent by the `publr` command (`publr --site <address>`), run here as the device whose token comes in `Authorization: Bearer`; answers `{ "code", "out", "err", "failure" }` (`failure` the name of the failure it ended with). `--as` is refused; without a device's token, `401` |
| `GET /api/sites/size` | an administrator (signed in, or a device with their token): what a clone would bring down, `{ "database_bytes", "media_files", "media_bytes" }` (media without its resized copies), and `items`, what of a project's folder it takes (`tests` among them). Without one, `401` |
| `POST /api/sites/pack` | an administrator (signed in, or a device with their token): this site made into a bundle for a clone (the `publr` command's `clone`, [CLI](cli.md#the-publr-command)), in a process of its own; `{ "media": "none" }` leaves the media files out. Answers `202` at once; asking again starts it over. Without one, `401` |
| `GET /api/sites/pack/progress` | the same person: where the pack is, `{ "state", "through", "made", "why" }`: `packing` with `through` in ten-thousandths, `made` with `made` as `{ "bytes", "publr", "name", "parts" }`, `failed` with `why`, or `none` |
| `GET /api/sites/pack?offset=<n>` | the same person: one piece of it, up to 1 MiB; the last piece removes it |
| `GET /api/agent/<code>` | the shell script Build's setup command pipes into `sh`: the `publr` command's installer (`https://publr.dev/install.sh`), then `publr login <site> --claim <code>` and `publr skill install`. Anyone may fetch it; the code (`device offer`) is the credential, once, for ten minutes. A code that is not one answers `404` with a script that says so |
| `GET /.well-known/oauth-protected-resource` (also `…/mcp`) | where `/mcp`'s tokens come from: `{ "resource", "authorization_servers", "bearer_methods_supported" }`, at the admin's address |
| `GET /.well-known/oauth-authorization-server` | the OAuth metadata: the code flow with PKCE (S256), public clients, open registration ([Authentication: MCP clients](auth.md#mcp-clients)) |
| `POST /oauth/register` | body `{ "client_name", "redirect_uris" }`: a client registered (`201`, its `client_id`); a return address that is not `https://`, `http://` to this machine or a tool's own scheme is `400 invalid_redirect_uri` |
| `GET /oauth/authorize` | `response_type=code`, `client_id`, `redirect_uri`, `code_challenge`, `code_challenge_method=S256`, `state`, `scope`: the request kept (`device authorize`), then `303` to the approve page; a client or return address that does not check out is `400`, never followed |
| `POST /oauth/token` | form `grant_type=authorization_code`, `code`, `code_verifier`, `client_id`, `redirect_uri`: `{ "access_token", "token_type": "Bearer", "scope" }` once (`device exchange`); anything else `400 invalid_grant` |
| `POST /mcp` | one JSON-RPC message from an MCP client (protocol `2025-06-18`, JSON answers): `initialize`, `ping`, `tools/list`, `tools/call` with `setup` (where the site's folder is, when it is on the caller's computer), `guide` and `run` (a command's words, run as `/api/cli` runs them). Without a device's token, `401` with `WWW-Authenticate` naming the metadata. `GET /mcp` is `405`: there are no streams |

Any route takes a device's token in `Authorization: Bearer <token>` instead of the
session cookie, and then needs no CSRF token. The token comes from signing in by link:
`POST /api/device.start`, the person approves at the link it answers,
`POST /api/device.poll` until `approved`, then `POST /api/device.claim` once
([Authentication: Devices](auth.md#devices)).

Behind an identity-aware proxy that takes its own bearer token (oauth2-proxy with Google, for
the `publr` command signed in to Google), `Authorization` carries the proxy's token and the
device's token goes in `X-Publr-Device: <token>`, which is read first.

## Authentication

| Route | What |
|---|---|
| `POST /api/auth/sign-in` | body `{ "email", "password" }`; sets the `publr_session` cookie (for the whole domain when an app answers on a subdomain); returns `{ "user_id", "expires_at", "csrf" }`. An app's own sign-in form posts here |
| `POST /api/auth/sign-out` | revokes the cookie's session; needs `X-Csrf-Token`; returns `{ "signed_out" }` |
| `GET /api/auth/session` | `{ "authenticated", "user_id", "roles", "csrf" }` for the cookie |
| `GET /auth/<provider>` | starts signing in with a provider a plugin declares (`?next=` a path on this site to land on): for a provider elsewhere keeps `state` and a PKCE verifier in the `publr_auth` cookie for ten minutes and redirects to it; for one that asks first, a page with its field; for passkeys, the prompt (its challenge kept in the cookie); `404` for a provider not offered or one only a link leads to |
| `POST /auth/<provider>` | the asking page's form, `value` and `next` (same origin): sends a one-time link (`identity.ask`) and says to check the inbox; the field again with what was wrong, or `Too many tries` |
| `GET /auth/<provider>/callback` | where the browser comes back: a provider elsewhere's `code` and `state`, checked against the cookie; a one-time link's `code` (a page with one button for a link someone asked for; at once for one the plugin made). The plugin says who it stands for; that account is signed in (`identity.sign_in`), or the identity linked to the signed-in account (`identity.link`), and the browser goes to `next`; anything refused lands on `/admin/login?identity=refused` |
| `POST /auth/<provider>/callback` | same origin: the link's button (`code`, `next`), or the passkey prompt's answer (`code`, as JSON) checked against the cookie's challenge |
| `POST /api/auth/set-password` | body `{ "token", "password" }` from a set-password link; activates the account, returns `{ "user_id" }`; `404` when the token is wrong, used or expired |
| `POST /api/auth/sign-up` | body `{ "app", "user_type", "email", "display_name", "language" }`: a member's own account of a user type that allows it, on an app it opens; emails a set-password link to the type's page there, in `language` (optional, the page's); `{ "sent": true }` either way; `429` after a few from one address or for one email |
| `POST /api/auth/reset` | body `{ "app", "email", "language" }`: emails an account of a user type that opens the app a link to set a new password; `{ "sent": true }` either way; `429` as sign-up |

How accounts, sessions and set-password links work is in
[Authentication](auth.md).
