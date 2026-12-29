const { test, expect } = require('@playwright/test');
const { pathToFileURL } = require('node:url');

for (const guide of ['map', 'chat-journey', 'phone-journey', 'records-journey', 'usage-recall-journey', 'capture-journey', 'android-journey', 'sessions-journey', 'permissions-journey', 'coordination-journey']) {
  for (const [width, height] of [[320, 600], [820, 1180], [1280, 600]]) {
    test(`${guide} keeps Back and Next in place at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto(`/docs/${guide}/`);
      const count = await page.locator('nav button').count();
      expect(count).toBeGreaterThan(1);
      const back = page.getByRole('button', { name: 'Back', exact: true });
      const next = page.getByRole('button', { name: 'Next', exact: true });
      const controls = [back, next];
      if (guide === 'map' && width <= 820) controls.push(page.getByRole('button', { name: 'Map', exact: true }));
      const boxes = () => Promise.all(controls.map(button => button.boundingBox()));
      const title = page.locator('.info h2');
      await page.locator('nav [aria-current]').click();
      // Start partway down the page. A forced scroll on every step would move the targets.
      await page.locator('.info').evaluate(panel => {
        panel.scrollIntoView({ block: 'start' });
        window.scrollBy(0, -60);
      });
      const initial = await boxes();
      const heading = await title.boundingBox();
      for (const box of initial) {
        expect(box.y).toBeGreaterThanOrEqual(0);
        expect(box.y + box.height).toBeLessThanOrEqual(heading.y);
      }
      await expect(back).toBeDisabled();
      for (const direction of [1, -1]) {
        const target = direction === 1 ? initial[1] : initial[0];
        for (let i = 1; i < count; i++) {
          const before = await title.innerText();
          // A locator click could find a button even after it moved.
          await page.mouse.click(target.x + target.width / 2, target.y + target.height / 2);
          await expect(title).not.toHaveText(before);
          expect(await boxes(), await title.innerText()).toEqual(initial);
        }
        await expect(direction === 1 ? next : back).toBeDisabled();
        await expect(direction === 1 ? back : next).toBeFocused();
      }
      await page.locator('.info summary').click();
      await page.locator('.info').evaluate(panel => panel.scrollIntoView({ block: 'start' }));
      const open = await boxes();
      await next.focus();
      for (let i = 1; i < count; i++) {
        await page.keyboard.press('Enter');
        expect(await boxes(), await title.innerText()).toEqual(open);
      }
      await expect(next).toBeDisabled();
      await expect(page.locator('.src li').first()).toBeVisible();
    });
  }

  if (guide === 'map') continue;
  test(`${guide} fits all four headings over their tracks offline`, async ({ page }) => {
    await page.goto(pathToFileURL(`docs/${guide}.html`).href);
    for (const width of [320, 360, 820, 821, 1280]) {
      await page.setViewportSize({ width, height: 620 });
      const { headings, clientWidth, scrollWidth } = await page.locator('.map').evaluate(map => {
        map.scrollIntoView({ block: 'start' });
        const track = map.querySelector('.track').getBoundingClientRect();
        const lane = track.width / 4;
        const headings = [...map.querySelectorAll('.lanes span')].map((heading, i) => {
          // Measure the words. A grid cell can fit while its text is clipped.
          const range = document.createRange();
          range.selectNodeContents(heading);
          const text = range.getBoundingClientRect();
          const center = track.left + (i + 0.5) * lane;
          return {
            name: heading.textContent,
            fits: text.width > 0 && text.left >= track.left && text.right <= track.right,
            offset: Math.abs(text.left + text.width / 2 - center),
          };
        });
        return { headings, clientWidth: map.clientWidth, scrollWidth: map.scrollWidth };
      });
      expect.soft(scrollWidth, `diagram overflow at ${width}px`).toBe(clientWidth);
      expect(headings).toHaveLength(4);
      for (const { name, fits, offset } of headings) {
        expect.soft(fits, `${name} clipped at ${width}px`).toBe(true);
        expect.soft(offset, `${name} off center at ${width}px`).toBeLessThan(1);
      }
    }
  });
}

for (const guide of ['map', 'chat-journey', 'records-journey', 'usage-recall-journey', 'capture-journey', 'android-journey', 'sessions-journey', 'permissions-journey', 'coordination-journey']) {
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
    await expect(page.locator('#back')).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(page.locator('#return')).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(page.locator('#next')).toBeFocused();
    await page.keyboard.press('Tab');
    if (guide === 'map') {
      await expect(page.getByRole('link', { name: 'Who can say yes to a tool?' })).toBeFocused();
      await page.keyboard.press('Tab');
    }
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
    await page.locator(`footer a[href="../${other}/"]`).click();
    await expect(page).toHaveURL(`/docs/${other}/`);
    await page.locator('a[href="../phone-journey/"]').click();
    await expect(page).toHaveURL('/docs/phone-journey/');
  });
}

const stories = {
  'Neovim plugin': ['chat', 'sessions', 'records'],
  'Agents': ['permissions'],
  'session-control': ['coordination'],
  'Capture service': ['capture'],
  'Android app': ['android', 'phone'],
  'Usage': ['usage-recall'],
  'Recall': ['usage-recall'],
};
const artifact = process.env.LOUISELM_SITE_ARTIFACT || '_build/html';
for (const [layout, url] of [
  ['source', guide => pathToFileURL(`docs/${guide}.html`).href],
  ['built file', guide => pathToFileURL(`${artifact}/docs/${guide}/index.html`).href],
  ['served', guide => `/docs/${guide}/`],
]) {
  for (const [width, colorScheme] of [[320, 'dark'], [1280, 'light']]) {
    test(`map panel opens each story by keyboard from ${layout} at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 620 });
      await page.emulateMedia({ colorScheme });
      const panel = page.locator('.info');
      const links = panel.getByRole('link');
      for (const [part, guides] of Object.entries(stories)) {
        for (const [i, guide] of guides.entries()) {
          await page.goto(url('map'));
          await page.getByRole('button', { name: part }).click();
          await expect(panel.locator('h2')).toHaveText(part);
          await expect(links, part).toHaveCount(guides.length);
          await expect(panel.getByText('Read the full story')).toBeVisible();
          await panel.getByRole('button', { disabled: false }).last().focus();
          for (let tab = 0; tab <= i; tab++) await page.keyboard.press('Tab');
          await expect(links.nth(i)).toBeFocused();
          const title = await links.nth(i).innerText();
          await page.keyboard.press('Enter');
          await expect(page).toHaveURL(url(`${guide}-journey`));
          await expect(page.locator('h1')).toHaveText(title);
        }
      }
    });
  }
}

test('map arrows keep working when a focused story link disappears', async ({ page }) => {
  await page.goto('/docs/map/');
  const links = page.locator('.info').getByRole('link');
  const first = await links.allTextContents();
  await links.first().focus();
  await page.keyboard.press('ArrowRight');
  await expect(links).toHaveText(['Who can say yes to a tool?']);
  await page.keyboard.press('ArrowLeft');
  await expect(links).toHaveText(first);
});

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

test('a note can stay local or arrive before the phone knows', async ({ page }) => {
  await page.goto('/docs/map/');
  await page.locator('a[href="../capture-journey/"]').click();
  await page.getByRole('button', { name: /Ask for text/ }).click();
  const route = page.locator('nav [aria-current]');
  await page.getByRole('button', { name: 'Show transcription off' }).click();
  await expect(page.locator('#sample')).toContainText('No audio to OpenAI');
  await expect(route).not.toHaveAccessibleName(/OpenAI/);
  await expect(route.locator('.bar')).toBeHidden();
  await page.getByRole('button', { name: 'Show transcription on' }).click();
  await expect(route).toHaveAccessibleName(/OpenAI/);
  await expect(route.locator('.bar')).toBeVisible();

  await page.locator('a[href="../map/"]').click();
  await page.locator('a[href="../android-journey/"]').click();
  await page.getByRole('button', { name: /Lose the reply/ }).click();
  await expect(page.locator('#sample')).toContainText('1 note waiting');
  await page.getByRole('button', { name: 'Look on the laptop' }).click();
  await expect(page.locator('#sample')).toContainText('1 note saved');
  await page.keyboard.press('ArrowRight');
  await expect(page.locator('.info h2')).toContainText('Retry the same note');
});

for (const [guide, step, action, kept, changed] of [
  ['sessions-journey', 4, 'Try the Large Model', 'ID      clock-42', 'Model   Large'],
  ['permissions-journey', 6, 'Check another file', 'Saved       spell hours.txt', 'Ask again'],
  ['coordination-journey', 6, 'See a later turn', '10 + 15 = 25 minutes', 'Working on signs'],
]) {
  test(`${guide} example changes and resets by keyboard`, async ({ page }) => {
    await page.goto('/docs/map/');
    await page.locator(`footer a[href="../${guide}/"]`).click();
    await expect(page).toHaveURL(`/docs/${guide}/`);
    await page.locator('nav button').nth(step - 1).click();
    const sample = page.locator('#sample');
    const before = await sample.innerText();
    expect(before).toContain(kept);
    expect(before).not.toContain(changed);
    await page.getByRole('button', { name: action }).focus();
    await page.keyboard.press('Enter');
    await expect(sample).toContainText(kept);
    await expect(sample).toContainText(changed);
    await page.keyboard.press('Space');
    await expect(sample).toHaveText(before);
    await page.keyboard.press('ArrowLeft');
    await page.keyboard.press('ArrowLeft');
    await expect(page.locator('.info h2')).toHaveText(new RegExp(`^${step - 2}\\. `));
  });
}
