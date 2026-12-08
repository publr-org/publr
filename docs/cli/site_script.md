# CLI: `site_script`

The scripts plugins may put on the site's pages, and an administrator's approval of each. A
plugin declares them in `.site_scripts` (loaded from an `https://` address, or a file inside
the plugin written into the page), and its `site.output` provider places one on a page by
name ([What a plugin adds to every page](../plugins.md#what-a-plugin-adds-to-every-page)).
Publr writes it before `</body>` only once it is approved as it is now: a new version of the
plugin that changes its address or its file shows it as not approved again. Approving or
revoking builds the pages again. Administrators only; no plugin may call these. The same is
under Settings › Plugins › the plugin, Adds to every page (Remove and Add to pages). Back
to the [CLI reference](../cli.md).

| Command | What |
|---|---|
| `site_script list --plugin <p>` | Every script the plugin declares: what it does, where it loads from (`src`, or `file_bytes` for a file), whether it is approved |
| `site_script approve --plugin <p> --script <s>` | Approve it as it is now; `NotFound` when the plugin declares no such script |
| `site_script revoke --plugin <p> --script <s>` | Take the approval back; the plugin's other pieces stay on the pages |

```
$ publr --as-admin site_script approve --plugin pixels --script pixel
{ "approved": true }
```
