# Build reference

Requires Zig 0.17.1 (`.zigversion`). `build.zig` only wires steps together;
each concern lives in `build/<topic>.zig`.

## Steps

| Step | What it does |
|---|---|
| `zig build` | Build `zig-out/bin/publr` with the apps under `apps/` (none in this repository) and check they compile (`publr check-apps`), then note each compiled-in plugin's remote another compiled-in plugin switches off (`publr check-plugins`; a note, never a failure). The first build also compiles the Zig compiler the binary carries (`../lib/zig`, about two minutes); the cache keeps it after that. |
| `zig build run -- <args>` | Build and run. |
| `zig build test` | Run all tests: the core (`src/p.zig`, built with the fixture apps under `fixtures/apps/`), every plugin compiled in from `plugins/` (`publr.zon`), and the scripts (`scripts/tidy.zig`, `scripts/vendor.zig`, `scripts/smoke.zig`, `scripts/parity.zig`). |
| `zig build check` | `zig fmt --check` + `tidy`, without building Publr: seconds, the check on every push. |
| `zig build verify` | The core's tests + `zig fmt --check` + `tidy`: one compile of the core, the check to run after every change. |
| `zig build verify-full` | `test` + wasm32-wasi compile of the core + `zig fmt --check` + `tidy` + `smoke` + `parity` + `two-mode` + `browser` + `upgrade`. Each builds Publr its own way, so it takes minutes; run it before a commit. |
| `zig build wasm` | Compile the core for wasm32-wasi; part of `verify-full`. |
| `zig build smoke` | Run the built binary through every entry point from a fresh folder; part of `verify-full`. |
| `zig build parity` | Run the example every `--help` prints and check its answer; `zig build parity -- vault.` only the operations whose names hold it. |
| `zig build upgrade` | Update every release's upgrade site in `.zig-cache/upgrade-sites/` (the releases' assets, fetched there by CI) with this build and check it (`-Dupgrade-from=<release>` for one, `-Dupgrade-previous=<publr>` to prove the release before still runs on the result, `-Dupgrade-binary=<publr>` to test that binary instead); part of `verify-full`. See [Updates](../updates.md). |
| `zig build upgrade-fixture` | Make this version's upgrade site and carry the lived site on to it, in `.zig-cache/upgrade-sites/`, with this build or `-Dupgrade-binary`; the Release workflow runs it with the release binary and attaches both to the release. |
| `zig build migration-draft` | Draft `src/lib/db/migrations/unreleased.zig` from what `schema.sql` adds to the last release's. |
| `zig build deprecations [-- --before <day>]` | Each operation on its way out (`publr.Deprecated`): the day it goes, what replaces it, what to change, and where it is declared under `src/`. Asks the binary this build makes (`plugin surface`). |
| `zig build surface -- write\|check\|prompt …` | `scripts/surface.zig` for the Release workflow: the release's surface file, the check against the previous release's (nothing past its removal day still here; before 1.0 nothing gone without an entry in `BREAKING.md`, from 1.0 nothing gone that was not deprecated until its day) and the migration prompt, `BREAKING.md`'s `## Unreleased` entries first. |
| `zig build two-mode` | Run every test plugin installed and compiled in, and compare the answers. |
| `zig build sandboxed-plugins` | Build the plugins under `-Dsandboxed-plugins` as installed plugins into `zig-out/sandboxed-plugins/<name>.wasm`, with the `publr` just built; see [The plugins](#the-plugins). |
| `zig build scale` | With a shop's plugins under `-Dplugins` (or the preset's): build them as modules, install them in a fresh site and take one big order through every step at 20, 200 and 2,000 lines (other sizes after `--`), each step's cost held to its budget; see [The scale check](#the-scale-check). Not part of `verify-full`: it builds thirteen modules with LLVM and takes minutes. |
| `zig build shop-size -- make --out <folder>` | Make a shop the size and shape of a real one (lapkop.pl, measured in `scripts/shop_size/shape.zig`), the same on every run of a seed: `categories.ndjson`, `products.ndjson` (each with its variants), `pages.ndjson`, `outsized.ndjson` (one 668 KB description) and the image files under `media/`, as `publr seed` and `media sync` take them. `--scale` widens lapkop (1.6: ~7,800 products, ~490 categories), `--media` the files they share (3,000), `--pages` (50), `--big` camera-sized files among them (6, several MiB each), `--seed`. About 40 s and 340 MB at the defaults. `zig build shop-size-test` runs its tests. |
| `zig build shop-size -- check --work <folder> --command <publr command> --publr <publr>` | The catalog made (or `--catalog`), loaded onto a branch of a new site through the `publr` command an agent has, then every admin page, list command, preview and the branch's merge review walked, then the branch merged; each step timed and measured, `<work>/results.json` set beside `--previous`. The Release workflow runs it on its Linux build; see [The shop-size check](#the-shop-size-check). `load`, `walk`, `export`, `serve` and `score` are its parts. |
| `zig build browser` | Build the browser target into `zig-out/browser/` (`publr.wasm`, `index.html`, `publr-worker.js`); see [Publr in the browser](browser.md). |
| `zig build vendor-import` | Re-import `vendor/` from local upstream archives (`-Darchives=<dir>`, default `.vendor-archives/`). |
| `zig build vendor-cache-check` | Prove a no-op build recompiles no vendor C. |

## Options

| Option | Default | Used by |
|---|---|---|
| `-Dtarget`, `-Doptimize` | native, Debug | all |
| `-Darchives=<dir>` | `.vendor-archives` | `vendor-import` |
| `-Dbrowser-debug=true` | `false` | `browser` (Debug wasm with panic messages) |
| `-Dapps=<dir>` | `apps` | the folder of apps compiled in, relative to this repository; absent is none (`build/apps.zig`) |
| `-Dapps-max=<n>` | `32` | how many apps one project may compile in, 1 to 1024 |
| `-Dplugins=<dir>` | `plugins` | the folder of plugins, one each, relative to this repository; `publr.zon` beside it names the ones compiled in (`.plugins = .{ .native = ... }`), the rest are built for the sandbox |
| `-Drelease` | `false` | a release build: `publr --version` prints the version alone; any other build adds `+dev.<commit>`, the version being the release it started from (the Release workflow builds with it) |
| `-Dpreset=<dir>` | none | a project's parts at once: `<dir>/apps`, `<dir>/plugins` and `<dir>/publr.zon` (each option above still wins); the binary reads the preset's apps wherever it runs when the project has no `apps/` of its own; a change to its `publr.zon`, or a plugin folder added or removed, configures the build again |

## Vendors and libraries

stb, libwebp, dav1d and libavif are vendored **as-is** under `vendor/` and compiled once into
a static library per target (`fast`, always). Zig's cache keeps it
built between runs. There is no plugin manager: to update, download the
upstream archive, verify its checksum or signature by hand, place it in
`.vendor-archives/`, run `zig build vendor-import`, review the diff. Each
`vendor/<name>/VERSION.zon` records the upstream, archive name and SHA-256.

SQLite, the HTTP server, the auth primitives and the dependency index come in
as Publr's own libraries from the sibling repos (`../lib/{sqlite,http,auth,deps}`,
`../pjsx`, `../jit`, path dependencies in `build.zig.zon`; see
[Dependencies](dependencies.md)).
`build/core.zig` imports their modules into the core; each library's own
`build.zig` builds it for whatever target the core asks for, wasm32-wasi
included (the browser build drives `publr_http` offline, with no socket).

## The apps

`build/apps.zig` compiles in every folder under `-Dapps` (`apps/` by default); each must
carry its `app.zon`, whose `.name` (`[a-z][a-z0-9_]*`) is the app's id, whatever its
folder. For each app it generates one module: its templates as text for the engine to read at
startup, its generated client code (the island loader `src/adapters/apps/islands.js`, the
toolbar, the PublrJS runtime from `../publr-js/dist` and the stores of its interactive
components) as its `/_app/*` assets, `app.zon`, `public/style.css` and the JIT's
preflight as its run-time stylesheet's inputs, `interactive/*.ptsx` lowered by
`pjsx_gen` like the admin's views (`build/apps/embed.zig`), and its `middleware.zig`,
which imports `publr` and every built-in plugin. An app without `style.css`,
`interactive/` or `middleware.zig` gets empty placeholders. The generated `apps` module
lists them all; `src/adapters/apps/spec.zig` reads it at compile time, and a name, a
mount or a role that is not valid fails the build there. Nothing generated is committed.

Core ships no app. Its own tests and the smoke build a second binary, `publr-fixture`,
with the fixture apps under `fixtures/apps/`: `www` at the root, `docs` under `/docs`
and `portal`, which has no pages, on a subdomain.

## The plugins

`build/sandboxed_plugins.zig` builds each plugin for the sandbox the way its users do
(`build/plugin_compile.zig`): the `publr` just built runs `plugin prepare`, the Zig running
the build compiles what it printed, with its cache under `.zig-cache/publr-plugins`, and
`publr plugin check --file --no-examples` makes the module whole, as the `publr` command's
`plugin build` does with the compiler it carries (`../lib/zig`: no LLVM). That compiles the
plugin, the `publr` module and a generated root that exports the module's entry points
(`publr_alloc`, `publr_free`, `publr_invoke`, `publr_manifest`) for `wasm32-freestanding`
with a 256 KiB stack, by Zig's own backend (no LLVM, so modules are larger than an LLVM
build's). `zig build sandboxed-plugins`, which builds the modules Publr ships, compiles
with LLVM instead, optimised for speed (`--llvm`): an installed plugin runs metered in
WAMR's interpreter, where LLVM's code takes three to four times fewer instructions than
Zig's own backend's; the test plugins keep the command's backend, so its path stays
tested. The `publr` module is the core's own source, packed into the binary with the build
(`sdk_archive`); what the sandbox never reaches (SQLite, the HTTP server, the apps) is an
empty module in its place, so a plugin that reaches for them fails to compile. The manifest
(see
[Plugins](../plugins.md#installed-plugins-dlp)) is read by running `publr_manifest` in the
sandbox and written into the module's `publr` custom section. The WebAssembly runtime
itself is `../lib/wasm` (WAMR's fast interpreter, vendored), a path dependency like
SQLite. Each folder the build packs lists its files as inputs, so a change to `src/`
packs the SDK again.

Core's tests, parity and smoke add the test plugins under `src/server/sandboxed_plugins/testdata/` (test inputs, not plugins of the product):
`greeter`, its next version `greeter_next`, which asks for more, `farewell`, and
`sampler`, which declares every part of the plugin contract once; `recorder`, compiled
into the two-mode check's native binary only, which keeps every structure change it
hears; and `postcard`, which the smoke installs in that binary.

## Smoke test

`smoke` (`scripts/smoke.zig`) runs the fixture binary from a fresh directory:
`--version`, `heartbeat check`, `--help`, `init`, `user sign_in`,
`--as` role checks, generated passwords, set-password links, the fixture plugin
added and enabled with `plugin add` and `enable`, its operation called (and refused to nobody), `serve` + a
real `GET /api/health` and `POST /api/auth/sign-in`, then the apps: a
published post, `build` into a folder per app, and `serve` answering the home page,
the post's page, a fragment, the stylesheet, a page of the app under `/docs` and the app
on a subdomain. Then the plain binary, with no apps, answers `/` with the admin. Last,
the binary with the test plugins compiled in (the two-mode check's) serves the admin on
port 8092: `sampler`'s page at its own route, its page's entry in the Settings sidebar
and its item in the top bar, the page reading the port from the plugin's state; its
operator command refused without the key and answered with it; and `--sampler-in`, its
CLI pre-command hook, running a command in another folder; then a content type, a
taxonomy, a field group and `postcard` added and enabled through the running server,
each heard by `recorder`, as the apps loaded at start were. It listens on port 8090, away from the dev default (8080), so it never
collides with a running `serve`.

`verify-full` can also run one local hook: when `PUBLR_VERIFY_HOOK=<executable>`
is set, the executable runs after the browser build with the arguments
`<publr binary> <browser dir> <work dir>` and its exit code gates `verify-full`.
Nothing in the repo depends on it; it exists so a machine can add its own
checks (for example a headless-browser smoke of the wasm build) without
adding tools or scripts to the codebase.

## Two-mode check

`two-mode` (`scripts/two_mode.zig`) proves that a plugin does the same whichever way it
runs. It builds Publr twice from the same sources, with the fixture apps: once with
`greeter`, `farewell` and `sampler` compiled in, once with none. In a fresh project for
each it creates the same admin and editor, adds, enables and grants the three modules in
the second, then makes the same calls of both (`scripts/two_mode/scenario.zig`): every
operation as the admin, the editor, nobody and the operator, the refusals, bad flags and
failures included, the hooks' effects, the records, types, field group and roles the
plugins leave, and every `--help`. Exit code, output and error must match, ids and times
masked; any difference fails `verify-full` and prints both answers.

Every field of the manifest is placed in `scripts/two_mode/coverage.zig`: exercised by a
test plugin and a call, or named as the sandbox's own (its limits, the content it may
reach, the domains, `depends_on`). A field added to the manifest fails the build there
until it is placed, and so does a hook stage or field shape no test plugin uses.

## Parity check

`parity` (`scripts/parity.zig`) proves that the documentation works. For every
registered operation it makes a directory of its own, seeds a database with
what the examples name (`scripts/parity/world.zig`: an admin to pass to `--as`,
an editor who can sign in, an invited account holding the documented token, the
`post` and `page` types, a live record with a revision behind it, one with
parked changes, a draft, and a trusted sign-on issuer), then asks the built binary for
`<namespace> <verb> --help`, takes the example command line out of what it
printed, and runs exactly that. The one exception is `sign_on redeem`: a
sign-on token is good for a minute, so no printed one can work, and parity
signs a fresh one with the seeded issuer's key in its place.

The answer is parsed into the operation's `Out` and compared with the
`example_out` printed beside it: the same fields, the same optionals set or
null, lists empty or not together, flags and enums equal. Ids, timestamps,
counts and generated passwords differ every run and are not compared, and a
documented list is a sample rather than a census.

It fails when an example names something that does not exist, when the printed
command cannot run as printed, and when an operation's real answer stops
matching its documented one.

## Continuous integration

`.github/workflows/check.yml` runs `zig build check` (formatting and tidy, without
building Publr) on every push to `main` and every pull request. `verify.yml` runs every
check of `verify-full`, one step each so the first failure ends the run; a Release runs
it beside its builds and publishes nothing unless it passes, and it can be run by hand.
The browser smoke is agent-only, so it is skipped there.
The sibling repositories come from `.github/actions/workspace`, which checks
out the latest `main` of `lib`, `pjsx`, `jit`, `ui`, `icons` and `publrjs`
beside this one, builds `publrjs` with Vite+ into `../publr-js/dist`, and
installs Zig. Each run's summary lists the commit of every repository it built.
Another repository building on Publr uses the same action after checking out
itself and `publr`.

## `tidy` rules

`verify` fails on any of these in `build.zig`, `build/`, `src/`, `scripts/`:

- line over 100 columns;
- trailing whitespace;
- top-level `var`;
- `usize` in a declaration (constants, fields, function signatures);
- empty `catch {}`;
- single-letter identifiers;
- abbreviated identifiers, checked per segment of every declared name
  (`op_id`, `OpId`, `stmt`, `tx`, `rc`, `tmp`, ...);
- fewer than two assertions in a non-trivial function;
- functions longer than 70 lines;
- control flow (`if`, `while`, `for`, `switch`) without a blank line before
  and after it;
- `if`/`else` bodies without braces;
- em dashes in Markdown.

The rules live in `scripts/tidy/`; every message can carry a hint from
`PUBLR_TIDY_HINT` (empty by default).

## Debugging

`zig build` is a Debug build with DWARF, so `lldb zig-out/bin/publr -- --db data/publr.db
record list --type post` works as is. For VS Code, `.vscode/launch.json` has three
CodeLLDB configurations: `publr serve (8090)`, `publr <command>` (asks for the arguments)
and `publr tests`, which runs `zig build test-exe` first to put the test binary at
`zig-out/bin/publr-tests`. Breakpoints in `.zig` files work; the recommended extensions are
`vadimcn.vscode-lldb` and `ziglang.vscode-zig`.

## The scale check

`zig build scale -Dplugins=../plugins` (or `-Dpreset=<dir>`) guards what plugins cost,
installed and compiled in. It is declared when the plugins' folder holds the shop's thirteen
plugins and `checkout/e2e/budgets.sh`. The step builds the modules and two Publrs of its
own, whatever `publr.zon` compiles in: one with none of the shop compiled in, which gets
the modules installed, and one with all thirteen compiled in. It runs that script on each,
one after the other: for each order size a fresh site, the staff's steps on one order (add
lines, set customer, place, the first and the tenth payment, view, refund, history, the
order's page) and a visitor's over HTTP (add to cart, view, choose delivery, place). Publr itself counts each
step (`PUBLR_COUNTERS`, [plugins.md](../plugins.md#what-a-request-cost)): instructions,
calls into core, invocations, instances, the most memory a plugin held, core's call scratch
and request arena. Each figure is held to the step's row in `checkout/e2e/budgets.txt`; one
over its budget fails the step with the size, the step, the measure and both numbers. The
budgets live with the plugins they measure. Compiled in, a step's row is named
`compiled.<step>`: nothing is counted in instructions, calls or instances there, so the row
holds the pieces of work the plugins began, the most memory they held together, and core's
call scratch and request arena. To set them again after a deliberate change:
`MEASURE=1 sh checkout/e2e/budgets.sh <publr> <modules>` prints what it measured as rows
(`-` for the modules with a Publr that has the shop compiled in).

It is its own step, not part of `verify` or `verify-full`: the modules are compiled with
LLVM (minutes from an empty cache) and the run itself takes about a minute.

## The shop-size check

`zig build shop-size -- check --work <folder> --command <publr command> --publr <publr>
[--previous <results.json>]` is a shop the size of lapkop.pl run the way an agent runs one, so
a release that breaks at that size fails before it goes out. The Release workflow runs it on
its Linux x86_64 build with the `publr` command built from `cli`, and attaches the results as
`shop-size.json`, which the next release's run is set beside. Run it before a release by hand
with a build of your own (`zig build -Doptimize=ReleaseFast`); the budgets are for a release
build.

1. The catalog (`make` at its defaults, or `--catalog <folder>`): 491 categories, 7,827
   products with 7,846 variants, 50 pages, 3,000 images.
2. The load, every step timed (`scripts/shop_size/load.zig`): a new Polish site (`publr new`)
   in `<work>/sites`, with its own config in `<work>/config` (`PUBLR_CONFIG`, no browser
   opened), a branch `catalog-load`, the products and pages plugins, the `category` taxonomy
   and the old store's fields, the terms one by one, the images copied into the branch's media
   folder and one `media sync`, a sample of 20 products and their variants seeded, the shop's
   own pages (`scripts/shop_size/app/`: a product, a category, the newest) written and shown,
   then the rest seeded, the variants, the pages, and the one product too large for any limit
   (its refusal expected).
3. The walk (`scripts/shop_size/walk.zig`): signed in to the branch's admin, every admin page
   reachable by a link from `/admin` (two addresses a route, six a path), every `list` and
   `query` command `publr --commands` names, the preview of a product, a listing and the
   newest products, and `merge review` page by page with the review page in the live admin.
4. The merge (`scripts/shop_size/merging.zig`): the branch compared whole (`merge diff` until none
   waits), `merge accept` in the site, then the site counted for the branch's products.

A step fails on out of memory (said by the command, shown on the admin's problems page, or
logged by the server as `request arena full` meanwhile), a 500, a refusal, or over its
budget (`walk.zig`: an admin page or a preview 2 s, a list command 5 s, a review page 10 s;
`merging.zig`: comparing 300 s, accepting 60 s).
The load stops at its first failure; the walk goes on and counts them. Each step reports its
time, the server's CPU time, instructions (macOS) and peak memory, and the command's own peak
memory. The exit status is 1 when a step failed. The work folder is emptied by the next run
(it carries `.shop-size-work`); one holding anything else is refused.

`shop-size export --catalog <folder> --out <folder> --address <http://host:port>` writes the
catalog as an old shop's export (`produkty.csv` with variants, `kategorie.csv`,
`strony.csv`), and `shop-size serve --folder <catalog>/media --port <n>` answers its image
addresses: the input of the shop-move agent eval (`cli/evals/shop-move`), whose run
`shop-size score` judges.
