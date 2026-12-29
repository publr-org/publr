import { test, expect } from "@playwright/test";

// The menus and controls whose parts read a value their root provides: a part drawn outside
// its root throws, and the whole editor stays blank.

test("the top bar's menu opens", async ({ page }) => {
  await page.goto("/editor-site/manual.html?fixture=blocks/paragraph");
  await page.locator('[data-topbar] button[title="Options"]').click();
  await expect(page.getByRole("menuitem", { name: "Show wire output" })).toBeVisible();
});

test("a block's toolbar and settings have their menus", async ({ page }) => {
  await page.goto("/editor-site/manual.html?fixture=blocks/paragraph");
  await page.frameLocator("[data-canvas-host] iframe").locator('[data-pb-block="paragraph"]').first().click();
  await page.locator('[data-block-toolbar] button[title="Align text"]').click();
  await expect(page.getByRole("menuitem", { name: "Align text center" })).toBeVisible();
  await page.keyboard.press("Escape");
  await page.locator('[data-sidebar] button[title="Section actions"]').first().click();
  await expect(page.getByRole("menuitem", { name: "Reset" })).toBeVisible();
});

test("a step of the type scale takes a new size", async ({ page }) => {
  await page.goto("/editor-site/design.html");
  await page.locator("[data-builder-nav] button", { hasText: "Type scale" }).click();
  await page.locator('[data-part="type-scale-toggle"]').first().click();
  await page.getByRole("slider", { name: "Custom Display Size" }).press("ArrowRight");
  await expect(page.locator("[data-builder-draft]")).toHaveText("Draft");
});
