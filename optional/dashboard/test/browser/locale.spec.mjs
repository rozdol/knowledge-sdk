import { test, expect } from './fixtures.mjs';

test.use({ locale: 'ru-RU' });

test('Russian login, search and language selection across navigation and reload', async ({ page, host }) => {
  await page.goto(host.origin);
  await expect(page.locator('html')).toHaveAttribute('lang', 'ru');
  await page.getByLabel('Ключ доступа').fill(host.secret);
  await page.getByRole('button', { name: 'Войти' }).click();
  await page.getByLabel('Поиск записей', { exact: true }).fill('Ada');
  await page.locator('.search-form').getByRole('button', { name: 'Поиск' }).click();
  await page.getByRole('button', { name: 'Ada Synthetic', exact: true }).first().click();
  await expect(page.getByRole('dialog')).toContainText('Ссылки на источники');
  await page.keyboard.press('Escape');
  await page.getByRole('link', { name: 'Финансы', exact: true }).click();
  await expect(page.locator('h1')).toHaveText('Обзор финансов');
  await page.getByRole('button', { name: 'English' }).click();
  await expect(page.locator('h1')).toHaveText('See the financial picture.');
  await page.getByRole('link', { name: 'Contacts', exact: true }).click();
  await expect(page.locator('h1')).toHaveText('Stay close to your network.');
  await page.reload();
  await expect(page.locator('html')).toHaveAttribute('lang', 'en');
  await page.getByRole('button', { name: 'Русский' }).click();
  await expect(page.locator('h1')).toHaveText('Ваш круг общения');
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
});

test('language switch before login and Russian navigation', async ({ page, host }) => {
  await page.goto(host.origin);
  await page.getByRole('button', { name: 'English' }).click();
  await expect(page.getByLabel('Access secret')).toBeVisible();
  await page.getByRole('button', { name: 'Русский' }).click();
  await page.getByLabel('Ключ доступа').fill(host.secret);
  await page.getByRole('button', { name: 'Войти' }).click();
  for (const [path, title] of [
    ['/agenda', 'Время для важного'], ['/medical', 'История анализов'],
    ['/memory', 'Всё полезное под рукой'], ['/learning', 'Что вас интересует?'],
    ['/search', 'Поиск записей'], ['/', 'Ваши знания как на ладони']
  ]) {
    await page.locator(`a[href="${path}"]`).first().click();
    await expect(page.locator('h1')).toHaveText(title);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }
  await page.getByRole('button', { name: 'Выйти' }).click();
  await expect(page.getByLabel('Ключ доступа')).toBeVisible();
});
