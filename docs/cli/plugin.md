| `plugin surface [--limit <n>] [--offset <n>]` | What this Publr offers plugins: every operation (`call:<operation>`, core's and built-in plugins'), host function (`host:<function>`), core event (`event:<event>`, which a plugin's `emit:` and `hook:` name) and mod core applies (`mod:<mod>`), 200 a page, with `publr` (this release), `deprecated` (each item on its way out, its kind and day) and `more`. A plugin using what this list lacks in one of core's namespaces, or built with a later Publr, is refused as it is installed and as it is loaded |
# CLI: `plugin`

Every plugin is either **built-in** (compiled into the binary: always enabled, full access,
changed only by a new build) or **installed** (a `.wasm` file loaded at runtime into the
sandbox, where it can do only what an administrator granted it). `plugin list` shows both;
every other command manages installed ones. See
[Plugins](../plugins.md#installed-plugins-dlp) for how one is written and built. Every
command here is for administrators. Back to the [CLI reference](../cli.md).

An installed plugin is **added** first: listed, running nothing. **Enabling** it creates its
content types and grants what it asks for at the low and medium tiers; high-tier requests
wait. A module added for a plugin already there becomes its **next version**; **update**
applies it and keeps the version it replaces, which **rollback** goes back to. The admin
does the same from Settings > Plugins, where Upload plugin adds a module and opens the screen
to enable it, or to update it.

| Command | What |
|---|---|
| `plugin list [--limit <n>] [--offset <n>]` | The plugins, built-in then installed by name (`mode` native or sandboxed), 50 a page (`--limit` up to 200): version, enabled or not, why an enabled one is not running (`problem`), what waits for approval, an update waiting; `total` counts them all |
| `plugin labels --names <a,b>` | Each plugin as people read it, in the caller's language: the words its summary opens with (`Bank transfer: …` is "Bank transfer"), else its name. Plugins may call it without asking (an order's timeline names the plugin that did something) |
| `plugin get --name <n>` | A built-in plugin too (`mode` native: every request granted, nothing to update). Every request with its tier, its state, the types it names and each flag it asked for as set now; the versions; why it can't be enabled (`blocked`) and which remotes are off (`off`), in words; an update's `stops` and `switches_off`; `new` when it was added and never enabled |
| `plugin add --file <path>` | Add a module from this machine (`--as-admin` only); a new plugin, or the next version of one; over one never enabled, it takes its place as new |
| `plugin upload --file <name> --data <base64> [--offset <n>] [--last false]` | Add a module sent a piece at a time: what the admin's Upload plugin button sends |
| `plugin enable --names <a,b> [--grants <json>]` | Start one or several: their content types created, low and medium granted, high pending; for one plugin, `--grants` sets what its review left (`[{ "key", "on", "publish": false }]`: a key on is granted whatever its tier, off denied, each flag it asked for on or off). Refused while one depends on a plugin that is not running and not among them, naming the command that starts them together |
| `plugin disable --names <a,b>` | Stop one or several; their grants, content types and records stay. Refused while an enabled plugin depends on one, naming it and the command that stops them together |
| `plugin update --name <n>` | Apply the next version, granting what it asks for; the current one is kept |
| `plugin rollback --name <n>` | Go back to the version the last update replaced |
| `plugin cancel_update --name <n>` | Drop the next version |
| `plugin grant --name <n> --key <k>` | Grant one request: a permission, a hook, a raised limit, an added status |
| `plugin revoke --name <n> --key <k>` | Take one back; the plugin's next call answers denied |
| `plugin deny --name <n> --key <k>` | Refuse one; enabling again does not grant it |
| `plugin set_grant --name <n> --key <k> [--on true\|false] [--drafts\|--private\|--internal\|--publish true\|false] [--domains <list>]` | Switch a permission or one of the flags it asked for on or off, never past what it asked for; `--domains` replaces the domains `http.fetch` may reach |
| `plugin remove --name <n> [--trash <keys>]` | Uninstall it: off the list, into the trash. Its data stays, except the pieces named (`type:<handle>`, `taxonomy:<handle>`, `internal:<collection>`, `fields:<group>`, `role:<name>`), each moved to the trash as an entry of its own. Refused, like disable, while an enabled plugin depends on it |
| `plugin data --name <n>` | What data it has, installed or not: its content types (with their records), taxonomies, internal record collections, custom field groups and roles, each with a key; one in the trash names its entry (`trash restore` brings it back) |
| `plugin erase_data --name <n> --pieces <keys>` | Erase pieces of an uninstalled plugin's data for good, kept or in the trash. Final: a device lists it for its person instead |
| `plugin translations` | Core's words (`publr`) and each plugin, with the languages its translation plugins (`language_<plugin>_<locale>`) are in, then each of the site's languages with the plugins it has no translation for. Translation plugins are never listed by `plugin list`: they are here in `packs`, each with its version, mode, whether it is enabled and whether its module is missing here |
| `plugin install_language --locale <code>` | Install a language for every plugin: the marketplace's index for it (`translations/<locale>.json`) read in the background, each translation plugin it has for a plugin here installed and enabled, core's first. Answers an id; `job answer` reads `{ names, lacking }`, the plugins it has none for in `lacking` |
| `plugin left_behind` | Uninstalled plugins whose data is still here, with their pieces and the plugin's own trash entry |
| `plugin scaffold --name <n> [--page list\|form]` | The files of a new plugin with a page of its own in the admin, `{ path, content }`, to write into `plugins/<name>/` of the site's folder and build with the `publr` command's `plugin build`; writes nothing |
| `plugin check --dir <folder>` | The plugin checks over a plugin's source, here, before or without a build: money, times and references kept as plain numbers or text, JSON in text, an untrusted write taking facts the server owns, an import outside the folder. Each problem with its file and line; exits 1 when there is any. A `Why:` line in the field's `///` passes a name check. `plugin prepare` runs the same checks first for a plugin on `define` |
| `plugin check --file <module.wasm> --dir <folder> [--views <folder>] [--with <x.wasm>]... [--types] [--no-examples]` | A module compiled outside this binary, against this release's SDK, made whole and checked: the source checks over `--dir`, its manifest read by running it and written into its `publr` sections with its source (and its lowered views' browser code from `--views`), what its sandboxed build leaves out said, its examples run beside the site's plugins (this binary's with no site here) and every `--with` module, installed in the order given (a plugin's requirements before it). `--types` writes its types beside its views; `--no-examples` leaves the examples unrun. Installs nothing (`plugin add --file` does). Refuses a module that carries its manifest already; exits 1 when it fails, 2 for wrong words |
| `plugin prepare --name <n> [--dir <folder>] --out <folder> [--with <x.wasm>]... [--interfaces <file>]` | Everything a compiler outside this binary (the `publr` command's) needs to build the plugin, written into a new or empty folder: this release's SDK (`sdk/`), the plugin's docs module, its lowered views and the published interfaces it builds against, beside `<name>.wasm`, the module to build. The source checks run first. Prints the build as JSON: `args`, the compiler's arguments after its own executable (absolute paths, the output included), `module`, `views` (null without views) and `dir`; the compiler adds what is its own after `args` (its compiler_rt, its wasm flags, its cache). The interfaces are the site's here, those in `--interfaces` (a site elsewhere's, `{ "interfaces": [...] }` as `plugin interfaces` answers), or this binary's with neither. Exits 1 when the plugin cannot build, 2 for wrong words. `publr plugin build` from the `publr` command runs it, then the compiler, then `plugin check --file` |
| `plugin module --name <n> [--offset <n>]` | An installed plugin's module, the bytes this site runs, for a build elsewhere that takes it with `plugin build --with <n>.wasm`: `name`, `version`, `size` (the whole module), `offset`, `data` (the piece, base64, up to 8 MiB) and `more` (ask again from `offset` plus the piece's length). Not found for a built-in plugin or one not installed |
| `plugin sdk --out <folder>` | Writes the SDK plugins of this release build against (`src/`, `stubs/`, `guest.zig`, the views' lowering tool) into a new or empty folder, for a compiler outside this binary |

A request's key is the permission's (`records.write`), a hook's (`after:record.save`,
`before:record.save`, `event:post.transitioned`), a raised limit's (`limit.cpu_ms`) or a status
the plugin adds to another's flow (`status:inventory.awaiting_stock`; its records leave by the
plugin's own transition out of it before it is revoked or denied). A key
nothing installed provides (`newsletter.send` without a newsletter plugin) is unavailable:
the plugin runs without it.

```
$ publr --as-admin plugin add --file ./zig-out/sandboxed-plugins/greeter.wasm
{ "name": "greeter", "version": "0.1.0", "update": false }
$ publr --as-admin plugin enable --names greeter
{ "plugins": [ { "name": "greeter", "enabled": true, "requests": [ { "key": "users.names", "state": "granted", … } ], … } ] }
$ publr --as-admin greeter greet --note hello
{ "total": 1 }
$ publr --as-admin plugin add --file ./greeter-0.2.0.wasm
{ "name": "greeter", "version": "0.2.0", "update": true }
$ publr --as-admin plugin update --name greeter
{ "version": "0.2.0", "previous": "0.1.0", … }
$ publr --as-admin plugin rollback --name greeter
{ "version": "0.1.0", "previous": "0.2.0", … }
```
