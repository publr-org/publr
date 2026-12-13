# CLI: `apps`

The project's apps as files, for an agent with no file system of its own (a chat app over
MCP, an agent sending commands with `--site`). An agent next to the project edits `apps/`
instead. Either way a running server loads the change on its own. What an app is made of is in [Apps](../apps.md). Back
to the [CLI reference](../cli.md).

Administrators only. With `publr serve` running they act on its apps folder, else on the
project's `apps/`. Paths are `<app>/<path>` inside the apps
folder: plain segments, no `..`, no hidden files.

## `files`

Every file of every app, sorted, with its size, a page of 200 at a time: `--after <next>`
continues it. `--prefix www/design/` keeps the paths starting with it.

## `read`

One file, up to 1 MiB: as text, or as base64 with `"encoding": "base64"` when it is not
UTF-8 (an icon, an image, a font).

## `write`

One file, created with its folders or replaced, up to 1 MiB: as text, or as base64 with
`--encoding base64` for any other file. It changes what visitors see once loaded, so a
device that may save drafts only is refused.

```
$ publr --site example.com apps write --path www/content/index.publr --content '<h1>Hi</h1>'
{ "path": "www/content/index.publr", "bytes": 11 }
$ publr --site example.com apps write --path www/public/favicon.ico \
    --content "$(base64 < favicon.ico)" --encoding base64
{ "path": "www/public/favicon.ico", "bytes": 15086 }
```

## `edit`

One part of a file changed: `old`, which must be in it exactly once, becomes `new`. Refused,
changing nothing, when `old` is not there or is there more than once. A small change
(a word in a heading, one rule in a stylesheet) without sending the whole file; refused to
a drafts-only device as `write` is.

```
$ publr --site example.com apps edit --path www/content/index.publr --old '<h1>Hi</h1>' --new '<h1>Hello</h1>'
{ "path": "www/content/index.publr", "bytes": 14 }
```

## `rename`

The name people read for an app, its `.label`, changed in its `app.zon` (the rest of the file
kept as it is) and live at once. The app's `.name`, its folder, its address and its content
stay. Refused to a drafts-only device as `write` is. In the admin it is **Rename** under
Settings › Apps.

```
$ publr apps rename --app www --label Bakery
{ "app": "www", "label": "Bakery" }
```

## `remove`

One file deleted. As `write`, refused to a drafts-only device.

## `load`

The apps read again into the running server, live at once; with no server running, only
checked, as `serve` would load them. A running server also loads them on its own, within
half a second of a file changing; this is for the answer. When they do not compile, it
fails with `NotLoaded` and why, and the apps loaded before keep serving.
When they load, the answer lists `warnings`: what the apps do that loads but is likely not
meant, each naming the app and the template, such as `Math.random()` in a page built ahead.
Change it, or say on the line before that it is meant (`// publr: random on purpose`).

```
$ publr apps load
1 apps loaded in http://127.0.0.1:8080, from apps
warning: [www] content/index.publr: Math.random() in a page built ahead draws a new page on
every build: it is rewritten and its cache purged each time, ...
```
`publr apps load --apps <dir>` checks another folder while no server runs.
