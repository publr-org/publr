# A site's tests

`publr test` opens the site in a browser and does what its visitors do: fills the cart, sends the
form, pays, and checks what came of it. The tests are files in the site's folder, under `tests/`.
They go where the site goes: into its branches and back when one is merged, and with a push, a
pull, a clone and a move to Publr Cloud (`node_modules` stays behind). Visitors never get them.
A site on a Publr that does not take tests yet gets the rest: the push says the tests stay here.

```sh
publr test                                                  # every test, on the site in this folder
publr test tests/checkout.test.ts --only "pays on delivery"
publr test --report                                         # and every step with a picture, in your browser
publr test --headed                                         # in a window you can watch
```

A test is JavaScript or TypeScript with the names Playwright uses. There is nothing to install but
a browser: Chrome, Chromium, Edge or Brave on this computer, or the one `PUBLR_BROWSER` names.

```ts
import { test, expect } from "publr/test";

test("a guest pays on delivery", async ({ page }) => {
  await page.goto("/products/jasmine-cloud");
  await page.getByRole("button", { name: "Add to bag" }).click();
  await expect(page.locator("#bag")).toContainText("Jasmine Cloud");
});
```

A file that imports `@playwright/test` runs as it is.

| Flag | What it does |
|---|---|
| `--url <site>` | Another site to test; the one in this folder when left out, if it runs. A path given to `page.goto` starts here |
| `--only <words>` | Only the tests whose name has the words |
| `--report` | Every step in plain words with a picture of the page, opened in your browser after the run |
| `--headed` | In a browser window you can watch, slowed down |
| `--slow <ms>` | How long to wait before each action; 500 with `--headed` |
| `--json` | What happened as JSON, with the steps when `--report` is given too |
| `--repeat <times>` | Runs them this many times, to find one that fails now and then |
| `--timeout <ms>` | How long one test may take; 30000 when left out |
| `--results <folder>` | Where the pictures of failed tests go; `test-results` when left out |

Exit 0: every test passed. 1: at least one failed. 2: none ran.

## The report

`publr test --report` opens a page with the tests on the left, the steps of one in the middle and the
page as it was at that step on the right, the element it was about marked. It opens at what
failed. The up and down arrows go through the steps, left and right through the tests, and space
plays them.

**A failed step is shown next to the last time it passed**: both pictures, what the test looked for
marked in the first and where it was in the second, and the words that are gone or new since. When
everything around it went too, the whole section is marked, and a line shows the gap it left.
**Differences** marks what is gone, what is new and what looks different, and says how far the rest
moved: a line taken out moves everything under it, and that is not a change of its own. Passing steps can be
compared too. The last passing run of each test is kept in `test-results/passed/`; only runs with
`--report` are, and a test that never passed in one has nothing to be compared with.

The page is a file, `test-results/report/index.html`, with its pictures beside it: it can be
kept or sent, and needs no server. The next run with `--report` replaces it. It shows what the test
typed and saw, so a test that signs in as a real person leaves that person's pages in it;
passwords typed are left out. `PUBLR_NO_BROWSER=1` writes it and opens nothing.

## What it does by itself

- **Waits.** A click waits until the element is there, visible, still, enabled and not covered; an
  `await expect(...)` waits up to 5 seconds. Never wait for a time.
- **Finds one.** When two elements match, it fails and lists them.
- **Starts clean.** Each test is a new visitor, with no cookies and nothing stored.
- **Says what was there.** A failure names the line, what was waited for, what was there instead,
  the page's own errors, and a picture of the page.
- **Notices a missing `await`.**

## What it has

- `page`: `goto`, `reload`, `goBack`, `url`, `title`, `waitForURL`, `waitForResponse`,
  `waitForEvent("popup")`, `on("dialog")`, `evaluate`, `screenshot`, `setViewportSize`, `keyboard`,
  `mouse`.
- Finding: `getByRole`, `getByLabel`, `getByText`, `getByPlaceholder`, `getByAltText`,
  `getByTitle`, `getByTestId`, `locator(css)`, `frameLocator(css)`, then `filter`, `first`, `last`,
  `nth`, `or`.
- Acting: `click`, `dblclick`, `hover`, `fill`, `clear`, `press`, `pressSequentially`, `check`,
  `uncheck`, `selectOption`, `setInputFiles`, `focus`.
- `expect`: for an element, a page or a value, with `.not`, `expect.poll` and `toPass`.
- `test.describe`, `beforeEach`, `afterEach`, `beforeAll`, `afterAll`, `test.use`, `test.step`,
  `test.skip`, `test.only`.
- Two people in one test: `await browser.newContext()`.

Anything else fails by its name and says what to use instead.
