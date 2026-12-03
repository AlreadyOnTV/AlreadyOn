// Run after building _site; serve it only on a temporary loopback port.
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const assert = require('node:assert/strict');
const { chromium } = require('../../web/node_modules/playwright');
const root = path.resolve(__dirname, '../../_site');
const server = http.createServer((request, response) => {
  const pathname = decodeURIComponent(new URL(request.url, 'http://localhost').pathname);
  const file = path.resolve(root, pathname === '/' ? 'index.html' : pathname.slice(1));
  if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || !fs.statSync(file).isFile()) {
    response.writeHead(404).end();
    return;
  }
  const type = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.png': 'image/png', '.svg': 'image/svg+xml' }[path.extname(file)] || 'application/octet-stream';
  response.writeHead(200, { 'Content-Type': type });
  fs.createReadStream(file).pipe(response);
});
(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  let browser;
  try {
    browser = await chromium.launch();
    const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.goto(base + '/');
    const setup = page.getByRole('button', { name: 'Setup Guides' });
    const howto = page.getByRole('button', { name: 'How To' });
    assert.equal(await page.locator('header a[href="setup.html"], header a[href="how-to.html"]').count(), 0);
    await setup.hover();
    assert.equal(await setup.getAttribute('aria-expanded'), 'true');
    assert.equal(await page.locator('#setup-menu').isVisible(), true);
    await howto.hover();
    assert.equal(await setup.getAttribute('aria-expanded'), 'false');
    assert.equal(await howto.getAttribute('aria-expanded'), 'true');
    assert.equal(await page.locator('#how-to-menu').getByRole('link', { name: 'Install Apps' }).isVisible(), true);
    await page.mouse.move(0, 0);
    await setup.focus();
    await page.keyboard.press('Enter');
    assert.equal(await setup.getAttribute('aria-expanded'), 'true');
    await page.keyboard.press('Tab');
    assert.equal(await page.evaluate(() => document.activeElement.textContent), 'Server Install');
    await page.keyboard.press('Escape');
    assert.equal(await setup.getAttribute('aria-expanded'), 'false');
    assert.equal(await setup.evaluate(el => el === document.activeElement), true);
    await page.goto(base + '/how-to-guide.html');
    for (const id of ['watch', 'tv', 'switch-profile', 'profile', 'settings']) {
      const img = page.locator(`#${id} img`);
      await img.scrollIntoViewIfNeeded();
      await img.evaluate(el => el.decode());
      assert.equal(await img.evaluate(el => el.naturalWidth > 0), true);
    }
    await page.getByRole('button', { name: 'Enlarge the Profile screenshot' }).click();
    assert.equal(await page.getByRole('dialog').isVisible(), true);
    await page.getByRole('button', { name: 'Close screenshot' }).click();
    await page.goto(base + '/guides.html#android');
    await page.waitForURL('**/how-to-apps.html');
    await page.goto(base + '/how-to-guide.html#updates');
    await page.waitForURL('**/how-to-apps.html#updates');
    await page.goto(base + '/technical.html#tls');
    await page.waitForURL('**/how-to-server.html#tls');
    assert.equal((await page.request.get(base + '/setup.html')).status(), 404);
    assert.equal((await page.request.get(base + '/how-to.html')).status(), 404);
    assert.deepEqual(errors, []);
    for (const width of [320, 390]) {
      const mobile = await browser.newContext({ viewport: { width, height: 844 }, isMobile: true, hasTouch: true });
      const tab = await mobile.newPage();
      await tab.goto(base + '/how-to-guide.html');
      const button = tab.getByRole('button', { name: 'How To' });
      await button.tap();
      assert.equal(await button.getAttribute('aria-expanded'), 'true');
      const menu = tab.locator('#how-to-menu');
      const box = await menu.boundingBox();
      assert.ok(box.x >= 0 && box.x + box.width <= width, `Dropdown must fit viewport ${width}: ${JSON.stringify(box)}`);
      await menu.getByRole('link', { name: 'Install Apps' }).tap();
      await tab.waitForURL('**/how-to-apps.html');
      assert.equal(await tab.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth), true);
      await mobile.close();
    }
    console.log('PASS: desktop hover, keyboard and ARIA; mobile touch/layout; redirects; screenshots; deleted indexes.');
  } finally {
    if (browser) await browser.close();
    await new Promise(resolve => server.close(resolve));
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
