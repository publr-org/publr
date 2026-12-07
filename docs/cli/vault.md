# CLI: `vault`

End-to-end vaults' people. Such a vault opens only on its members' own devices: the
browser seals what goes in and opens what comes out (`/_app/vault.js`). Each person has a
key pair made in their browser: the public half kept in clear, so others can let them in;
the private half kept in that browser alone (its own database, never sent), so a new
browser makes a new key and another member lets them in again. A vault a plugin opens for something, a chat's conversation, has a key of its own,
wrapped for each member's public key. Publr keeps all of it as it came and opens none of
it. Each command is a signed-in person's own; no plugin is granted any of them. Back to
the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `vault my_key` | Your public key and your private key, still locked, with the passkey and salt that unlock it; empty when you have made none |
| `vault set_my_key --public_key <b64> --locked <b64> --credential <b64> --salt <b64>` | Keep the key pair your browser made. A new key replaces the old one and drops every vault's key wrapped for it: another member lets you in again |
| `vault public_keys --users '["<id>",…]'` | People's public keys, to let them in; someone with none is left out |
| `vault members --vault <plugin>.<name> --instance <id>` | Members only: who holds the vault opened for `instance`, and its key wrapped for you. Anyone else: `NotFound` |
| `vault let_in --vault <v> --instance <id> --wraps '[{"user":…,"wrapped":…}]'` | A member lets people in, the key wrapped for each one's public key; the first one in opens the vault, themselves among them. Anyone else: `Denied` |
| `vault remove_member --vault <v> --instance <id> --user <id>` | A member takes someone out, or leaves; what they opened before they may have kept |

The vault must be one a type's records are sealed in end to end (`publr.vault.define(.{
.encrypted = .end_to_end })` named by a record type's `.vault`).
