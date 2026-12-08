# CLI: `vault`

End-to-end vaults' people. Such a vault opens only on its members' own devices: the
browser seals what goes in and opens what comes out (`/_app/vault.js`). Each person has a
key pair for each browser they use (each address counts: the admin and the site are two),
named by an id, the first 16 bytes of the public key's SHA-256 in hex: the public half kept
in clear, so others can let them in; the private half kept in that browser alone (its own
database, never sent). A new browser's key is let into the person's vaults by the next
member's browser that opens each. A vault a plugin opens for something, a chat's conversation, has a key of its own,
wrapped for each member's public key. Publr keeps all of it as it came and opens none of
it. Each command but `list` is a signed-in person's own; no plugin is granted any of them. Back to
the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `vault my_key` | Your public keys, one per browser, each with its id; empty when you have made none |
| `vault set_my_key --public_key <b64>` | Keep the public half of the key pair a browser made, beside your other browsers' keys; answers its id. Past 32 browsers, the oldest is forgotten |
| `vault public_keys --users '["<id>",…]'` | Every key of each person, to let them in; someone with none is left out |
| `vault members --vault <plugin>.<name> --instance <id> [--key <id>]` | Members only, and those holding it by a role: who holds the vault opened for `instance`, its key wrapped for your browser's key, or for the role you hold it by (`role`, `role_wrapped`), and members' keys it is not wrapped for yet (`waiting`). Anyone else: `NotFound` |
| `vault let_in --vault <v> --instance <id> --wraps '[{"user":…,"key":…,"wrapped":…}]' [--holder <hex>]` | A member lets people in, the key wrapped for each one's public key, and the roles the vault names (`{"role":…,"wrapped":…}`, with the key's fingerprint as `holder`); the first one in opens the vault, themselves among them. Anyone else: `Denied` |
| `vault remove_member --vault <v> --instance <id> --user <id>` | A member takes someone out, or leaves; what they opened before they may have kept |
| `vault role_keys [--vault <v>] [--key <id>]` | Each role a vault names (or `--vault` names): its public key and, while you hold the role, its private key wrapped for your browser's key; whether it needs a new one (`rotate`: someone holding a copy lost the role); for each role you hold a copy of, the keys of those holding it with no copy yet |
| `vault set_role_key --role <r> --public_key <b64> --wrapped <b64> --key <id>` | Someone holding the role makes its key pair, the private half wrapped for their browser's key. A second is a conflict, unless nobody holds a copy of the first any more |
| `vault let_in_role --role <r> --wraps '[{"user":…,"key":…,"wrapped":…}]'` | Someone holding a copy gives one to others holding the role (administrators too), wrapped for each of their keys |
| `vault role_vaults --role <r> [--limit <n>]` | Someone holding the role and a copy, while it needs a new key or one is on its way: the next vaults (up to 500) not yet sealed for the new key, how many are left, the new key's public half once one is on its way, and every key of those holding the role now |
| `vault rotate_role --role <r> --public_key <b64> [--copies '[…]'] --vaults '[{"vault":…,"instance":…,"wrapped":…}]'` | A step of the role's new key: the first gives its copies for those holding the role now, each seals up to 500 vaults for it. Everything opens with the old key until the last vault is sealed; then the new key replaces it in the same write. Another holder carries on with the same key |
| `vault forget_my_key --key <id>` | Forget one of your browsers' keys, with everything wrapped for it; your other browsers still open everything |
| `vault list [--instance <id>] [--offset <n>] [--limit <n>]` | Administrators only: every vault held by members, the record it was opened for and who holds it, since when and let in by whom; never its key or what is in it. What Settings › Security › Vaults shows |

The vault must be one a type's records are sealed in end to end (`publr.vault.define(.{
.encrypted = .end_to_end })` named by a record type's `.vault`).
