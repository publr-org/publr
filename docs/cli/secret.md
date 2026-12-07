# CLI: `secret`

Secrets plugins name but never hold: API keys and the like. A plugin declares the ones it
uses in `.secrets` (not a permission) and writes `{secret:NAME}` where the value goes in a
request it sends with `http.fetch`; the value is filled in as the request leaves. Names are
site-wide: plugins declaring the same one share its value. A
value comes from the environment variable of the same name when a built-in plugin declares
it or `PUBLR_SECRETS_FROM_ENVIRONMENT` lists it (names separated by spaces or commas), else
from what
an administrator set here, sealed in the system vault, whose key is sealed with the
project's key: `PUBLR_SECRET_KEY` (64 hex digits), else `secret.key` beside the database
(mode 0600, made when the first secret is set). Back the key up with the database: without it, what was set cannot be read again. A database that already holds sealed data never gets a new key made beside it: setting a value is refused (`KeyMissing`) until the right key is back, and `secret list` answers `key_fits: false` while the key here does not open what is sealed.
`secret.key` may be encrypted with passkeys instead (Settings › Security › Encryption key):
the file then holds the key only as each passkey wraps it, and after each start values
read as encrypted until a passkey decrypts it ([`encryption`](encryption.md)). A
value is never answered back. Administrators only; no plugin reaches these, but for
`secret digest`, a plugin's alone. Back to the
[CLI reference](../cli.md).

| Command | What |
|---|---|
| `secret list [--limit <n>] [--offset <n>]` | The secrets set (by name), then those declared and not set, 50 a page (`--limit` up to 200): where each value comes from (`environment`, `kept`, `missing`) and the plugins that declare it, installed and built in; `key` says where the key is, `total` counts them all |
| `secret set --name <NAME> --value <value>` | Set a value, replacing any; up to 8 KiB. Masked in the activity log |
| `secret digest --algorithm <a> --text <text> [--key] [--chain] [--encoding] [--compare]` | A plugin's alone: the hash of `--text` with its `{secret:NAME}` filled in by core (`md5`, `sha1`, `sha256`, `sha384`, `sha512`, or `hmac_sha256`, `hmac_sha384`, `hmac_sha512` keyed with `--key`, each `--chain` step first turning the key into its HMAC), as `hex` or `base64`; with `--compare`, `matches` says in constant time whether that signature is the digest. Each secret named is declared in the plugin's `.secrets` and set |
| `secret remove --name <NAME>` | Forget a value into the trash (`trash restore` puts it back in use); an environment variable of the same name is left as it is |

```
$ publr --as ada@example.com secret set --name STOCKS_API_KEY --value sk-...
{ "name": "STOCKS_API_KEY", "source": "kept", "used_by": ["stocks"], ... }
```
