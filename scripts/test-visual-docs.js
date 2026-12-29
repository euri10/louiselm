const { test, expect } = require('@playwright/test');

for (const guide of ['map', 'chat-journey']) {
  test(`${guide} works on a narrow screen from the keyboard`, async ({ page }) => {
    await page.setViewportSize({ width: 320, height: 640 });
    const requests = [];
    page.on('request', request => requests.push(request.url()));
    await page.goto(`/docs/${guide}/`);
    const current = page.locator('nav [aria-current]');
    const title = page.locator('.info h2');
    await page.keyboard.press('Tab');
    await expect(current).toBeFocused();
    const first = await title.innerText();
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('Enter');
    await expect(title).not.toHaveText(first);
    await page.keyboard.press('Tab');
    const code = page.getByText('Show the code files');
    await expect(code).toBeFocused();
    await page.keyboard.press('Enter');
    await expect(page.locator('.src li').first()).toBeVisible();
    await page.getByRole('button', { name: 'Back' }).click();
    await expect(title).toHaveText(first);
    await expect(page.locator('.src li').first()).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(320);
    expect(requests).toEqual([page.url()]);
    const other = guide === 'map' ? 'chat-journey' : 'map';
    await page.locator(`a[href="../${other}/"]`).click();
    await expect(page).toHaveURL(`/docs/${other}/`);
    await page.locator('a[href="../phone-journey/"]').click();
    await expect(page).toHaveURL('/docs/phone-journey/');
  });
}

test('a fold opens and Markdown colors leave every character in place', async ({ page }) => {
  await page.goto('/docs/chat-journey/');
  await page.getByRole('button', { name: /Fold finished work/ }).click();
  await page.getByRole('button', { name: 'Open the fold' }).click();
  await expect(page.locator('#sample')).toContainText('✓ Read note');
  await page.keyboard.press('ArrowRight');
  await page.keyboard.press('ArrowRight');
  await expect(page.locator('.info h2')).toContainText('Add Markdown colors');
  const sample = page.locator('#sample');
  const text = await sample.textContent();
  expect(text).toContain('[note](#door)');
  const target = sample.locator('.target');
  const color = await target.evaluate(link => getComputedStyle(link).color);
  await page.getByRole('button', { name: 'Take the colors off' }).click();
  await expect(target).not.toHaveCSS('color', color);
  expect(await sample.textContent()).toBe(text);
});
