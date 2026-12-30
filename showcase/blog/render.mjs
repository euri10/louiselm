import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { chromium } from 'playwright';

const check = process.argv[2] === '--check';
if (process.argv.length !== (check ? 3 : 2)) {
  throw new Error('Usage: node showcase/blog/render.mjs [--check]');
}

const post = join(import.meta.dirname, '../../blog/post-managing-coding-agents');
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ offline: true });
  for (const name of ['time-chart', 'path', 'task-card']) {
    const svg = readFileSync(join(import.meta.dirname, name + '.svg'), 'utf8');
    await page.setContent('<!doctype html>' + svg);
    const png = await page.locator('svg').screenshot();
    const file = join(post, name + '.png');
    if (check) {
      if (!png.equals(readFileSync(file))) throw new Error(`${name}.png differs from the rendering`);
    } else {
      writeFileSync(file, png);
    }
  }
} finally {
  await browser.close();
}
