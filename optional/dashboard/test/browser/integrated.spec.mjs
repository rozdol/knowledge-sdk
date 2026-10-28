import { test, expect, login } from './fixtures.mjs';

// Both real loopback processes stay alive throughout the test, with overlapping
// record IDs but different values, secrets and independent browser contexts.
test('P7 two processes isolate cookies, records, sessions and logout', async ({ browser, pairedHosts }) => {
  const { first, second } = pairedHosts;
  const a = await browser.newContext(), b = await browser.newContext();
  try {
    const one = await a.newPage(), two = await b.newPage();
    await login(one, first, '/contacts');
    await login(two, second, '/contacts');
    await expect(one.locator('main')).toContainText('Ada Synthetic');
    await expect(one.locator('main')).not.toContainText('Second tenant synthetic');
    await expect(two.locator('main')).toContainText('Second tenant synthetic');
    await expect(two.locator('main')).not.toContainText('Ada Synthetic');
    const cookieA = (await a.cookies()).find(cookie => cookie.name === 'kg_dashboard_session');
    const cookieB = (await b.cookies()).find(cookie => cookie.name === 'kg_dashboard_session');
    const crossed = await b.request.get(second.origin + '/api/v1/contacts', { headers: { Cookie: `kg_dashboard_session=${cookieA.value}` } });
    expect(crossed.status()).toBe(401);
    const reverse = await a.request.get(first.origin + '/api/v1/contacts', { headers: { Cookie: `kg_dashboard_session=${cookieB.value}` } });
    expect(reverse.status()).toBe(401);
    await one.getByRole('button', { name: 'Sign out', exact: true }).click();
    await expect(one.getByLabel('Access secret', { exact: true })).toBeVisible();
    await expect(two.getByRole('button', { name: 'Sign out', exact: true })).toBeVisible();
    const stillAuthorized = await b.request.get(second.origin + '/api/v1/contacts');
    expect(stillAuthorized.status()).toBe(200);
    expect(await stillAuthorized.text()).toContain('Second tenant synthetic');
    await expect(one.locator('main')).not.toContainText('Ada Synthetic');
  } finally { await a.close(); await b.close(); }
});

test('P7 combined domains preserve scope, evidence, dates and independent recovery', async ({ page, integratedHost: host }) => {
  const external = [], errors = [];
  page.on('request', request => { if (!request.url().startsWith(host.origin)) external.push(request.url()); });
  page.on('pageerror', error => errors.push(error.message));
  await login(page, host, '/finance');
  await page.getByLabel('Financial owner', { exact: true }).selectOption('financialowner_00000000000000000000000001');
  await page.getByRole('button', { name: 'Load financial reports', exact: true }).click();
  const positions = page.locator('.widget').filter({ has: page.getByRole('heading', { name: 'Positions', exact: true }) });
  await expect(positions.getByRole('cell', { name: '0.2', exact: true })).toBeVisible();
  await positions.getByRole('button', { name: 'View details', exact: true }).click();
  await expect(page.getByRole('dialog')).toContainText('0.04');
  await page.keyboard.press('Escape');
  await page.goto(host.origin + '/medical');
  await expect(page.getByLabel('Laboratory subject', { exact: true })).toHaveValue('');
  await page.getByLabel('Laboratory subject', { exact: true }).selectOption('person_00000000000000000000000011');
  await page.getByRole('button', { name: 'Load laboratory history', exact: true }).click();
  const history = page.locator('.widget').filter({ has: page.getByRole('heading', { name: 'Laboratory history', exact: true }) });
  await expect(history.getByRole('cell', { name: 'Negative', exact: true })).toBeVisible();
  await expect(history.getByRole('cell', { name: '777', exact: true })).toHaveCount(0);
  await history.getByRole('button', { name: 'View observation', exact: true }).first().click();
  await expect(page.getByRole('dialog')).not.toContainText('source_uri');
  await expect(page.getByRole('dialog')).not.toContainText('private-synthetic.pdf');
  await page.keyboard.press('Escape');
  await page.goto(host.origin + '/agenda');
  await expect(page.locator('main')).toContainText('KG workflow failed');
  await expect(page.locator('main')).not.toContainText('never expose');
  await page.route('**/api/v1/activity?**', route => route.fulfill({ status: 503, json: { error: { code: 'service_unavailable' } } }));
  await page.goto(host.origin + '/');
  const activity = page.locator('.widget').filter({ has: page.getByRole('heading', { name: 'Recent knowledge changes', exact: true }) });
  await expect(activity).toHaveAttribute('data-state', 'error');
  await expect(page.getByRole('button', { name: /Synthetic research resource.*Captured/ })).toBeVisible();
  await expect(page.getByText('KG digest notification', { exact: true })).toBeVisible();
  await page.unroute('**/api/v1/activity?**');
  await activity.getByRole('button', { name: 'Try again', exact: true }).click();
  await expect(activity).not.toHaveAttribute('data-state', 'error');
  await expect(page.locator('.widget[aria-busy="true"]')).toHaveCount(0);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1)).toBe(true);
  expect(await page.evaluate(() => window.injected)).toBeUndefined();
  expect(external).toEqual([]); expect(errors).toEqual([]);
  await page.evaluate(() => scrollTo(0, 0));
  await page.screenshot({ path: `../../output/playwright/p7-integrated-${test.info().project.name}.png`, fullPage: true });
});
