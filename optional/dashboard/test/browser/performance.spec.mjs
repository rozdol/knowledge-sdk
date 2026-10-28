import { test, expect, login } from './fixtures.mjs';
import { writeFile } from 'node:fs/promises';

test.setTimeout(600000);
test.skip(!process.env.DASHBOARD_PERFORMANCE_PROFILE, 'Release-scale performance is an explicit offline run.');
test('P7 measured Home first usable widget and terminal states', async ({ page, performanceHost: host }) => {
  test.setTimeout(600000);
  const external = [], failures = [], errors = [];
  page.on('request', request => { if (!request.url().startsWith(host.origin)) external.push(request.url()); });
  page.on('response', response => { if (response.status() >= 400) failures.push({ status: response.status(), path: new URL(response.url()).pathname }); });
  page.on('pageerror', error => errors.push(error.message));
  await login(page, host);
  // Do not abort the cold startup reads with the first reload. Browser abort
  // cannot cancel a Gateway invocation; leave the admission guard unchanged.
  await page.waitForLoadState('networkidle');
  await expect(page.locator('.widget[aria-busy="true"]')).toHaveCount(0, { timeout: 35000 });
  const samples = [];
  for (let index = 0; index < 35; index++) {
    const start = performance.now();
    await page.reload();
    await page.waitForFunction(() => [...document.querySelectorAll('.widget')].some(widget =>
      ['Recorded contact signals', 'Recent Captures', 'Recent KG notifications'].includes(widget.querySelector('h2')?.textContent) &&
      ['ok', 'partial', 'empty'].includes(widget.dataset.state)));
    const first = (performance.now() - start) / 1000;
    await expect(page.locator('.widget[aria-busy="true"]')).toHaveCount(0, { timeout: 35000 });
    const terminal = (performance.now() - start) / 1000;
    if (index >= 5) samples.push({ first, terminal });
    if (samples.length && samples.length % 5 === 0) {
      console.log(JSON.stringify({ project: test.info().project.name, measured: samples.length, first, terminal }));
    }
    // Preserve production request throttles while collecting a warm population.
    await page.waitForTimeout(Math.max(0, 3500 - terminal * 1000));
  }
  const statistics = key => {
    const values = samples.map(sample => sample[key]).sort((a, b) => a - b);
    return { median: (values[14] + values[15]) / 2, p95: values[28], max: values[29] };
  };
  const report = { profile: process.env.DASHBOARD_PERFORMANCE_PROFILE, project: test.info().project.name, browser: page.context().browser().version(), ruby: host.ruby,
    warmups: 5, samples, failures, errors, first: statistics('first'), terminal: statistics('terminal') };
  await writeFile(`../../output/playwright/p7-performance-${test.info().project.name}.json`, JSON.stringify(report, null, 2));
  expect(external).toEqual([]);
  expect(failures).toEqual([]); expect(errors).toEqual([]);
  expect(report.first.p95).toBeLessThanOrEqual(2);
  expect(report.terminal.p95).toBeLessThanOrEqual(30);
});
