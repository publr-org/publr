# CLI: `encryption`

Sensitive data while `secret.key` is encrypted with passkeys (Settings › Security ›
Encryption key). Then the server starts without the key: sensitive data stays encrypted
and reads as encrypted until someone allowed to decrypt it opens the key with a passkey.
From then on every record decrypts for whoever may read it, until the server stops or
someone encrypts it again. The data itself is always encrypted where it is kept; these
decide only whether the running server holds the key. The admin calls them Reveal and
Encrypt (a record's Sensitive data bar, the account menu). Each is its own permission
("Decrypt sensitive data with a passkey", high; "Encrypt sensitive data again", low), apart
from Secrets, which manages the key itself; administrators hold both. No installed
plugin's hook is ever on either. Back to the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `encryption decrypt --credential_id <id> --prf <answer>` | A passkey's PRF answer for its own salt (both base64url) unwraps the key kept in `secret.key`; the server keeps it in memory only. Refused when no passkey of the site gave that answer, and outside `publr serve`, which alone holds the key. Both fields are masked in the activity log |
| `encryption decrypt --recovery_code <code>` | Instead of a passkey, when every passkey is lost: the recovery code shown once as `secret.key` was encrypted (or made again since), case and dashes as you like. Refused when it is not the site's newest code |
| `encryption encrypt` | The server forgets the key, as at a start: sensitive data reads as encrypted until it is decrypted again. Nothing kept changes |

Only the running server keeps a decrypted key: the command line and the queue worker
never hold one, so there sensitive data reads as encrypted and writing it is refused.

```
$ publr --as ada@example.com encryption encrypt
{ "encrypted": true }
```
