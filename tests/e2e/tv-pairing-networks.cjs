// Exercise the owner editor and persisted CIDRs on the isolated test server.
const assert = require("node:assert/strict");

module.exports = async function tvPairingNetworks({ browser, login, url }) {
  const context = await browser.newContext();
  const page = await context.newPage();
  try {
    await login(page, "/admin/server", ".settings-grid");
    const endpoint = url + "/api/settings/server";
    const mode = page.getByLabel("TV Pairing Networks", { exact: true });
    const subnet = page.getByLabel("Trusted Subnet", { exact: true });
    const add = page.getByRole("button", { name: "Add Subnet", exact: true });
    const save = page.getByRole("button", { name: "Save Changes", exact: true });
    const saveAndReload = async () => {
      await Promise.all([page.waitForNavigation(), save.click()]);
      await mode.waitFor();
    };

    assert.equal(await mode.inputValue(), "private");
    await mode.selectOption("allowlist");
    await save.click();
    await page.getByText("Add at least one trusted subnet to restrict TV pairing", { exact: true }).waitFor();

    await subnet.fill("8.8.8.0/24");
    await add.click();
    await save.click();
    await page.getByText("TV pairing subnets must be private IPv4 or IPv6 unique-local CIDRs", { exact: true }).waitFor();
    await page.getByRole("button", { name: "Remove 8.8.8.0/24", exact: true }).click();

    await subnet.fill("192.168.50.42/24");
    await add.click();
    await subnet.fill("192.168.60.0/24");
    await save.click();
    await page.getByText("Choose Add Subnet or clear the Trusted Subnet field before saving.", { exact: true }).waitFor();
    assert.equal(await subnet.inputValue(), "192.168.60.0/24");
    assert.equal((await (await page.request.get(endpoint)).json()).tvPairingNetworkMode, "private");
    await subnet.press("Enter");
    await saveAndReload();
    assert.equal(await mode.inputValue(), "allowlist");
    const firstSubnet = page.getByRole("button", { name: "Remove 192.168.50.0/24", exact: true });
    await firstSubnet.waitFor();
    await page.getByRole("button", { name: "Remove 192.168.60.0/24", exact: true }).click();
    await saveAndReload();
    assert.deepEqual((await (await page.request.get(endpoint)).json()).tvPairingAllowedSubnets, ["192.168.50.0/24"]);

    await firstSubnet.click();
    await mode.selectOption("private");
    await saveAndReload();
    const settings = await (await page.request.get(endpoint)).json();
    assert.equal(settings.tvPairingNetworkMode, "private");
    assert.deepEqual(settings.tvPairingAllowedSubnets, []);
    console.log("PASS: TV pairing network validation, canonical CIDRs, removal, and saved mode");
  } finally {
    await context.close();
  }
};
