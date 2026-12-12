# A site's tests

`publr test` opens the site in a browser and does what its visitors do: fills the cart, sends the
form, pays, and checks what came of it. The tests are files in the site's folder, under `tests/`.

```sh
publr test --url http://shop.localhost
publr test tests/checkout.test.ts --url http://shop.localhost --only "pays on delivery"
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
| `--url <site>` | The site to test. A path given to `page.goto` starts here |
| `--only <words>` | Only the tests whose name has the words |
| `--repeat <times>` | Runs them this many times, to find one that fails now and then |
| `--timeout <ms>` | How long one test may take; 30000 when left out |
| `--results <folder>` | Where the pictures of failed tests go; `test-results` when left out |

Exit 0: every test passed. 1: at least one failed. 2: none ran.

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
