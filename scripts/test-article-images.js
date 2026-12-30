const { test, expect } = require('@playwright/test');
const { readdirSync, readFileSync } = require('node:fs');
const { join } = require('node:path');

const artifact = process.env.LOUISELM_SITE_ARTIFACT || '_build/html';

async function checkProportions(picture, route) {
  await picture.scrollIntoViewIfNeeded();
  await expect(picture).toBeVisible();
  const { src, width, height, expected } = await picture.evaluate(async img => {
    await img.decode();
    const { width, height } = img.getBoundingClientRect();
    return {
      src: img.currentSrc, width, height,
      expected: width * img.naturalHeight / img.naturalWidth,
    };
  });
  const message = `${route} ${src} is ${width}×${height}, expected height ${expected}`;
  expect.soft(Math.abs(height - expected), message).toBeLessThan(1);
}

for (const [width, height] of [[1920, 1080], [390, 844]]) {
  test(`MyST article pictures keep their proportions at ${width}px`, async ({ page }) => {
    // Use the same marker as check-public-artifact. This includes new blog posts.
    const pages = readdirSync(artifact, { recursive: true }).filter(file =>
      file.endsWith('.html') &&
      readFileSync(join(artifact, file), 'utf8').includes('<meta name="generator" content="mystmd"/>')
    );
    expect(pages).toContain('index.html');
    await page.setViewportSize({ width, height });
    for (const file of pages) {
      const route = '/' + file.replace(/index\.html$/, '');
      await test.step(route, async () => {
        await page.goto(route);
        const article = page.locator('article');
        await expect(article).toBeVisible();
        const pictures = await article.locator('img').all();
        if (route === '/') expect(pictures.length).toBeGreaterThan(0);
        for (const picture of pictures) await checkProportions(picture, route);
        // The book theme treats images in paragraphs as inline icons.
        await expect.soft(article.locator('p a img')).toHaveCount(0);
      });
    }
  });
}

test('the homepage links to the full picture and uses it for previews', async ({ page }) => {
  await page.goto('/');
  const picture = page.locator('article img[data-canonical-url="assets/louiselm-preview.png"]');
  await expect(picture).toBeVisible();
  await expect(picture).toHaveJSProperty('naturalWidth', 1280);
  await expect(picture).toHaveJSProperty('naturalHeight', 640);
  const src = await picture.getAttribute('src');
  expect(await picture.evaluate(img => img.closest('a')?.getAttribute('href'))).toBe(src);
  await expect(page.locator('meta[property="og:image"]')).toHaveAttribute('content', `https://louiselm.com${src}`);
});
