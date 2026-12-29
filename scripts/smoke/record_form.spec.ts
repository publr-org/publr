import { test, expect } from "@playwright/test";

// A type whose fields are laid out in tabs, one with a section in it. Each edit says it is
// saved: a part of the form that throws keeps the page saying "Saving…".

test("a form with tabs says when each edit is saved", async ({ page, publr }) => {
  await publr.signIn(page, "admin");
  await page.goto("/admin/content?type=bean");
  await page.getByRole("link", { name: "One" }).first().click();
  const saved = page.getByText("All changes saved");
  await expect(saved).toBeVisible();

  const edits = [["Basics", "Title", "Two"], ["Basics", "Farm", "Hill"], ["More", "Region", "North"]];
  for (const [tab, field, text] of edits) {
    await page.getByRole("tab", { name: tab }).click();
    await page.getByLabel(field).fill(text);
    await expect(page.getByText("Unsaved changes")).toBeVisible();
    await expect(saved).toBeVisible();
  }

  await page.reload();
  await expect(page.getByLabel("Title")).toHaveValue("Two");
  await expect(page.getByLabel("Farm")).toHaveValue("Hill");
  await page.getByRole("tab", { name: "More" }).click();
  await expect(page.getByLabel("Region")).toHaveValue("North");
});
