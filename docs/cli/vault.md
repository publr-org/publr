# CLI: `vault`

End-to-end vaults' people. Such a vault opens only on its members' own devices: the
browser seals what goes in and opens what comes out (`/_app/vault.js`). Each person has a
key pair made in their browser: the public half kept in clear, so others can let them in;
the private half kept in that browser alone (its own database, never sent), so a new
browser makes a new key and another member lets them in again. A vault a plugin opens for something, a chat's conversation, has a key of its own,
wrapped for each member's public key. Publr keeps all of it as it came and opens none of
it. Each command but `list` is a signed-in person's own; no plugin is granted any of them. Back to
the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `vault my_key` | Your public key and where its private half is kept (`this-browser`); empty when you have made none |
| `vault set_my_key --public_key <b64> --locked this-browser --credential this-browser --salt this-browser` | Keep the public half of the key pair your browser made. A new key replaces the old one and drops every vault's key wrapped for it: another member lets you in again |
| `vault public_keys --users '["<id>",…]'` | People's public keys, to let them in; someone with none is left out |
| `vault members --vault <plugin>.<name> --instance <id>` | Members only, and those holding it by a role: who holds the vault opened for `instance`, and its key wrapped for you, or for the role you hold it by (`role`, `role_wrapped`). Anyone else: `NotFound` |
| `vault let_in --vault <v> --instance <id> --wraps '[{"user":…,"wrapped":…}]' [--holder <hex>]` | A member lets people in, the key wrapped for each one's public key, and the roles the vault names (`{"role":…,"wrapped":…}`, with the key's fingerprint as `holder`); the first one in opens the vault, themselves among them. Anyone else: `Denied` |
| `vault remove_member --vault <v> --instance <id> --user <id>` | A member takes someone out, or leaves; what they opened before they may have kept |
| `vault role_keys [--vault <v>]` | Each role a vault names (or `--vault` names): its public key and, when you hold a copy, its private key wrapped for you; for each role you hold a copy of, who holds the role and has a key but no copy yet |
| `vault set_role_key --role <r> --public_key <b64> --wrapped <b64>` | Someone holding the role makes its key pair, the private half wrapped for their own key. A second is a conflict, unless nobody holds a copy of the first any more |
| `vault let_in_role --role <r> --wraps '[{"user":…,"wrapped":…}]'` | Someone holding a copy gives one to others holding the role (administrators too), wrapped for each one's key |
| `vault list [--instance <id>] [--offset <n>] [--limit <n>]` | Administrators only: every vault held by members, the record it was opened for and who holds it, since when and let in by whom; never its key or what is in it. What Settings › Security › Vaults shows |

The vault must be one a type's records are sealed in end to end (`publr.vault.define(.{
.encrypted = .end_to_end })` named by a record type's `.vault`).
