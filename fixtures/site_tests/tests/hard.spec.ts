import { test, expect, type Page } from "@playwright/test";

const said = (page: Page) => page.getByRole("status");

test.beforeEach(async ({ page }) => {
  await page.goto("/");
});

test("a button that comes late", async ({ page }) => {
  await page.getByRole("button", { name: "Late" }).click();
  await expect(said(page)).toHaveText("clicked Late");
});

test("a button that moves", async ({ page }) => {
  await page.getByRole("button", { name: "Moving" }).click();
  await expect(said(page)).toHaveText("clicked Moving");
});

test("a button that is disabled at first", async ({ page }) => {
  await page.getByRole("button", { name: "Soon" }).click();
  await expect(said(page)).toHaveText("clicked Soon");
});

test("a button that is covered at first", async ({ page }) => {
  await page.goto("/other.html");
  await page.goto("/#covered");
  await page.getByRole("button", { name: "Covered" }).click();
  await expect(said(page)).toHaveText("clicked Covered");
});

test("a button replaced while it is clicked", async ({ page }) => {
  await page.goto("/other.html");
  await page.goto("/#replaced");
  await page.getByRole("button", { name: /^Replaced/ }).click();
  await expect(said(page)).toHaveText(/^clicked Replaced \d+$/);
});

test("far down the page", async ({ page }) => {
  await page.locator("#far").click();
  await expect(said(page)).toHaveText("clicked Far away");
  await expect(page.locator("#far")).toBeInViewport();
});

test("named for a screen reader", async ({ page }) => {
  await page.getByRole("button", { name: "Close panel" }).click();
  await expect(said(page)).toHaveText("clicked Close panel");
});

test("a link to another page, and back", async ({ page }) => {
  await page.getByRole("link", { name: "Go elsewhere" }).click();
  await expect(page).toHaveURL("/other.html");
  await expect(page.getByRole("heading", { name: "Another page" })).toBeVisible();
  await page.goBack();
  await expect(page).toHaveTitle("Hard cases");
});

test("a page that answers slowly", async ({ page }) => {
  await page.getByText("Slow page").click();
  expect(page.url()).toContain("/slow");
  await expect(page.locator("h1")).toHaveText("It came");
});

test("a new tab", async ({ page }) => {
  const [tab] = await Promise.all([page.waitForEvent("popup"), page.getByRole("link", { name: "Open a tab" }).click()]);
  await expect(tab).toHaveTitle("Other");
  await tab.getByRole("link", { name: "Back home" }).click();
  await expect(tab).toHaveTitle("Hard cases");
});

test("fields", async ({ page }) => {
  await page.getByLabel("Email").fill("ada@example.com");
  await expect(page.getByLabel("Email")).toHaveValue("ada@example.com");
  await page.getByLabel("Email").fill("bob@example.com");
  await expect(page.getByLabel("Email")).toHaveValue("bob@example.com");
  await page.getByLabel("Email").clear();
  await expect(page.getByLabel("Email")).toBeEmpty();
  await page.getByLabel("Note").pressSequentially("zażółć A-1\nline");
  await expect(page.getByLabel("Note")).toHaveValue("zażółć A-1\nline");
  await page.getByPlaceholder("Search").fill("tea");
  await page.getByLabel("Story").fill("new");
  await expect(page.getByLabel("Story")).toHaveText("new");
  await page.getByLabel("Day").fill("2026-12-24");
  await expect(page.getByLabel("Day")).toHaveValue("2026-12-24");
});

test("boxes and lists", async ({ page }) => {
  await page.getByLabel("I agree").check();
  await expect(page.getByLabel("I agree")).toBeChecked();
  await page.getByLabel("I agree").uncheck();
  await expect(page.getByLabel("I agree")).not.toBeChecked();
  await page.getByLabel("Newsletter").check();
  await expect(page.locator("#styled")).toBeChecked();
  await page.getByLabel("Size").selectOption("Medium");
  await expect(said(page)).toHaveText("size m");
  await page.getByLabel("Size").selectOption({ value: "s" });
  await expect(page.getByLabel("Size")).toHaveValue("s");
});

test("narrowing and counting", async ({ page }) => {
  await expect(page.getByRole("listitem")).toHaveCount(3);
  await page.getByRole("listitem").filter({ hasText: "Coffee" }).getByRole("button").click();
  await expect(said(page)).toHaveText("clicked Add");
  await expect(page.getByRole("listitem")).toHaveText(["Tea Add", "Coffee Add", "Green tea Add"]);
  await expect(page.getByRole("listitem").filter({ has: page.getByRole("button", { name: "Add" }) })).toHaveCount(3);
  expect(await page.getByRole("listitem").filter({ hasText: /tea/i }).count()).toBe(2);
  await expect(page.getByRole("listitem").nth(1)).toContainText("Coffee");
  await expect(page.getByRole("listitem").last()).toContainText("Green");
});

test("files", async ({ page }) => {
  await page.getByLabel("CV").setInputFiles([{ name: "cv.txt", mimeType: "text/plain", buffer: Buffer.from("hello") }]);
  await expect(said(page)).toHaveText("files cv.txt:5");
});

test("a question is refused unless the test answers", async ({ page }) => {
  await page.getByRole("button", { name: "Ask" }).click();
  await expect(said(page)).toHaveText("answered false");
  page.once("dialog", (dialog) => dialog.accept());
  await page.getByRole("button", { name: "Ask" }).click();
  await expect(said(page)).toHaveText("answered true");
});

test("a form sent with Enter, its request seen", async ({ page }) => {
  await page.getByLabel("Name").fill("Ada");
  const answered = page.waitForResponse("/echo");
  await page.getByLabel("Name").press("Enter");
  const response = await answered;
  expect(response.status()).toBe(200);
  expect(await response.text()).toBe("Ada");
  expect(response.request().postData()).toBe("Ada");
  await expect(said(page)).toHaveText("sent Ada");
});

test("inside a shadow root", async ({ page }) => {
  await page.getByRole("button", { name: "In the shadow" }).click();
  await expect(said(page)).toHaveText("shadow");
});

test("inside a frame", async ({ page }) => {
  const card = page.frameLocator("#inner");
  await card.getByLabel("Card number").fill("4242");
  await card.getByRole("button", { name: "Pay" }).click();
  await expect(said(page)).toHaveText("frame card 4242");
});

test("inside a frame from another site", async ({ page }) => {
  const bank = page.frameLocator('iframe[title="Bank"]');
  await bank.getByLabel("Card number").fill("1111");
  await bank.getByRole("button", { name: "Pay" }).click();
  await expect(said(page)).toHaveText("frame bank 1111");
});

test("two visitors share nothing", async ({ page, browser, baseURL }) => {
  await page.evaluate(() => localStorage.setItem("who", "ada"));
  const other = await browser.newContext({ baseURL });
  const second = await other.newPage();
  await second.goto("/");
  expect(await second.evaluate(() => localStorage.getItem("who"))).toBeNull();
  expect(await page.evaluate((name: string) => localStorage.getItem(name), "who")).toBe("ada");
  await other.close();
});

test("a page that is not there says so", async ({ page }) => {
  const answer = await page.goto("/nothing-here");
  expect(answer?.status()).toBe(404);
});

test("an island filled late is read once it is there", async ({ page }) => {
  await page.goto("/?island");
  expect(await page.locator("#filled").innerText()).toBe("Filled by the island");
});

test("what a call changes is read once the call is answered", async ({ page }) => {
  await page.getByRole("button", { name: "Order" }).click();
  expect(await page.locator("#filled").innerText()).toBe("Ordered");
});
