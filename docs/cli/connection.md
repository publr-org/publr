# CLI: `connection`

A plugin's connections to accounts elsewhere (OAuth 2). A plugin declares one on a secret
in `.secrets` (`publr.Connected`); an administrator connects it from the plugin's page in
the admin, which runs the round trip in the browser (`/auth/<plugin>/<name>`, back at
`/auth/<plugin>/<name>/back`). Core swaps the code for a token in queued work and keeps it
sealed as that plugin's own secret, refreshed when it runs out; no command answers a token.
Administrators only. Back to the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `connection list [--plugin <name>]` | Every declared connection, or one plugin's: its secret and label, `status` (`none`, `connecting`, `connected`, `failed` with the provider's `message`), where Connect starts, the return path to register, and whether the client id is set (`ready`) |
| `connection remove --plugin <name> --name <connection>` | Disconnect: the tokens are forgotten; the plugin's requests naming the token are refused as missing until someone connects again |
| `connection start`, `connection finish` | The two halves of the round trip, made by the admin's `/auth` routes; not for typing |

```
$ publr --as ada@example.com connection list --plugin booking
{ "connections": [ { "name": "google", "status": "connected", ... } ] }
```
