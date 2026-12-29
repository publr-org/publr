# CLI: `job`

The work plugins queued. A plugin queues a job with `ctx.queue`, or declares one on a cron
`.schedule`; the server's worker process runs each once it is due, as its plugin, and removes
it when it is done. A job that fails runs again later, up to eight times; after the last it
stays, failed, with why. An `on` hook that fails runs the same way, listed as its plugin's
`on:<event>`. Core's own outside work (a download, a model's answer, the marketplace) is
queued the same way, as `publr`'s: what someone waits on answers at once with an id, read
with `job answer`. With no server running for the site or the branch, nothing runs them: a
command run then, which queued work or asks about jobs while some wait, says so on stderr
and names what starts the server (`publr start`, or `publr branch open --name <name>` for a
branch). Back to the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `job list [--after <next>]` | The jobs waiting to run, soonest first, then the ones that failed for good, a page of 200 at a time: `next` continues it |
| `job answer --id <id>` | What queued work someone waits on answered: `waiting` until it lands, then `done` with its answer, or `failed` with why. Only whoever asked reads it; kept a day |
| `job run --job <plugin>.<job> --fetched <file> [--input <json>]` | The local operator's (`--as-admin`), on a test site only (as `project set_clock`): one run of the job now, each `http.fetch` its plugin sends answered from the file and never sent, so no `http.fetch` grant is needed yet |

## `run`

Try a job that calls another server before its `http.fetch` grant is approved, and see what
it writes on the page. The file is a JSON list of up to 32 answers, each an address, a status
(200 unless given) and a body; an address ending in `*` answers every address it starts, the
longest first after an exact one. An address the list does not name fails the fetch
(`NotStubbed`). The answers are that run's alone: every other run, and every other plugin the
run calls, fetches as it would. The plugin's log shows each answer as `stubbed`. Refused
(`NotATestSite`) anywhere but a test site: on this computer, served over plain http at a
name for this machine, not hosted, not a copy.

```
$ cat forecast.json
[{ "url": "https://api.example.com/v1/forecast*", "body": "{\"temperature\":21}" }]
$ publr --as-admin job run --job weather.refresh --fetched forecast.json
{}
```
