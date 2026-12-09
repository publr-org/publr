# CLI: `site_script`

The scripts plugins may put on the site's pages, an administrator's approval of each, and
the settings the owner fills in for them. A plugin declares them in `.site_scripts` (loaded
from an `https://` address, or a file inside the plugin written into the page, with
`.settings`), and its `site.output` provider places one on a page by name ([What a plugin
adds to every page](../plugins.md#what-a-plugin-adds-to-every-page)). Publr writes it before
`</body>` only once it is approved as it is now and every required setting is filled in: a
new version of the plugin that changes its address or its file shows it as not approved
again. Approving, revoking or changing a setting builds the pages again. Administrators
only; no plugin may call these. The same is under Settings › Plugins › the plugin, Adds to
every page, each script on its own page. Back to the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `site_script list --plugin <p>` | Every script the plugin declares: what it does, where it loads from (`src`, or `file_bytes` for a file), whether it is approved |
| `site_script approve --plugin <p> --script <s>` | Approve it as it is now; `NotFound` when the plugin declares no such script |
| `site_script revoke --plugin <p> --script <s>` | Take the approval back; the plugin's other pieces stay on the pages |
| `site_script set --plugin <p> --script <s> --values '[{"name":"account","value":"A1"}]'` | Fill in its settings; an empty value clears one; only declared settings |
| `site_script pages --plugin <p> --script <s>` | Every page it goes on, built yet or not, by app and address, a page at a time (`--after`, `--limit`) |

```
$ publr --as-admin site_script approve --plugin pixels --script pixel
{ "approved": true }
```
