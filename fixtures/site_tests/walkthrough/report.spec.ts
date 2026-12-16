// The walkthrough `publr test --report` writes, walked as a person would: run first by
// `src/site_tests/check.zig`, which serves the runs' results under /results/.
import { test, expect } from "@playwright/test";

test("every test is listed, and one that failed opens where it failed", async ({ page }) => {
  await page.goto("/results/wrong/report/index.html");
  await expect(page.locator("nav button")).toHaveCount(10);
  await expect(page.getByRole("status")).toContainText("0 passed · 10 failed");
  await expect(page.locator(".steps .why").first()).toBeVisible();
  await expect(page.locator(".steps [aria-current=true]")).toHaveClass(/failed/);
});

test("the arrow keys walk the steps and the tests", async ({ page }) => {
  await page.goto("/results/hard/report/index.html");
  await expect(page.getByRole("status")).toContainText("passed · 0 failed");
  await page.locator("nav button").first().click();
  await expect(page.locator("#place")).toHaveText(/^1 of \d+$/);
  await page.keyboard.press("ArrowDown");
  await expect(page.locator("#place")).toHaveText(/^2 of \d+$/);
  await page.getByRole("button", { name: "Step before" }).click();
  await expect(page.locator("#place")).toHaveText(/^1 of \d+$/);
  await page.keyboard.press("ArrowRight");
  await expect(page.locator("nav button").nth(1)).toHaveAttribute("aria-current", "true");
});

test("a step shows the page as it was, what it pressed marked", async ({ page }) => {
  await page.goto("/results/hard/report/index.html");
  await page.locator("nav button").first().click();
  await page.locator(".steps button").filter({ hasText: "Late" }).first().click();
  await expect(page.locator(".shot .mark")).toHaveCount(1);
  await expect.poll(() => page.evaluate(() => [...document.images].every((one) => one.complete && one.naturalWidth > 0))).toBe(true);
});
