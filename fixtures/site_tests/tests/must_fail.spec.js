// Every one of these has to fail, with words that help.
import { test, expect } from "@playwright/test";
test.setTimeout(3000);
test.use({ actionTimeout: 1200, expectTimeout: 800 });
test.beforeEach(async ({ page }) => {
  await page.goto("/");
});
test("two match", async ({ page }) => {
  await page.getByRole("button", { name: "Twin" }).click();
});
test("stays covered", async ({ page }) => {
  await page.goto("/?stay#covered");
  await page.getByRole("button", { name: "Covered" }).click();
});
test("wrong text", async ({ page }) => {
  await expect(page.locator("h1")).toHaveText("Easy cases");
});
test("nothing matches", async ({ page }) => {
  await page.getByRole("button", { name: "Buy" }).click();
});
test("no await", async ({ page }) => {
  page.getByRole("button", { name: "Late" }).click();
});
test("a value", async () => {
  expect(1 + 1).toBe(3);
});
test("not ours", async ({ page }) => {
  await page.route("**/*", () => {});
});
test("no such option", async ({ page }) => {
  await page.getByLabel("Size").selectOption("Huge");
});
test("its own mistake", async ({ page }) => {
  page.nothing.here;
});
test("is there, and must not be", async ({ page }) => {
  await expect(page.locator("h1")).not.toBeVisible();
});
