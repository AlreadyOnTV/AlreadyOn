// Check logout with a real session on the isolated browser test server.
const assert = require("node:assert/strict");

module.exports = async function browserSignOut({ browser, login, url }) {
  const context = await browser.newContext();
  const page = await context.newPage();
  try {
    await login(page, "/admin/dashboard", ".profile-menu-trigger");
    await page.locator(".profile-menu-trigger").click();
    const logout = page.getByRole("button", { name: "Sign Out", exact: true });
    const endpoint = "**/api/auth/logout";
    const authStatus = url + "/api/auth/status";

    await page.route(endpoint, (route) => route.fulfill({ status: 503 }));
    await logout.click();
    await page.getByText("Could not sign out. Try again.", { exact: true }).waitFor();
    assert.equal((await (await page.request.get(authStatus)).json()).authenticated, true);

    await page.unroute(endpoint);
    await logout.click();
    const prompt = page.getByRole("dialog", { name: "Sign In", exact: true });
    await prompt.waitFor();
    assert.equal(await prompt.getByLabel("Username").inputValue(), "");
    assert.equal(await prompt.getByLabel("Password", { exact: true }).inputValue(), "");
    assert.equal((await (await page.request.get(authStatus)).json()).authenticated, false);
    await page.goto(url + "/admin/dashboard");
    await prompt.waitFor();
    assert.equal(await page.locator(".profile-menu-trigger").count(), 0);
    console.log("PASS: browser Sign Out retries on failure, revokes the session and prompts for fresh credentials");
  } finally {
    await context.close();
  }
};
