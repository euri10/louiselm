// Join only the two offline permission captures. Pass a different cache root as argv[2].
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { chromium } from 'playwright';

const root = process.argv[2] || join(homedir(), '.cache/louiselm-showcase');
const screen = dir => 'data:image/png;base64,' + readFileSync(join(root, dir, 'permission.png'), 'base64');
const home = mkdtempSync(join(tmpdir(), 'hero-'));
let browser;
try {
  browser = await chromium.launch({channel: 'chrome', env: {
    HOME: home, TMPDIR: home, XDG_RUNTIME_DIR: home, XDG_CONFIG_HOME: join(home, 'config'),
    XDG_CACHE_HOME: join(home, 'cache'), XDG_DATA_HOME: join(home, 'data'), XDG_STATE_HOME: join(home, 'state'),
  }});
  const page = await browser.newPage({offline: true, viewport: {width: 900, height: 510}, deviceScaleFactor: 3});
  await page.setContent(`<!doctype html><style>
    body { margin: 0; height: 100vh; display: flex; align-items: center; background: #14161b }
    #phone { border: 1px solid #728095; border-radius: 14px; margin-left: 6px }
  </style><img width="664" src="${screen('neovim')}"><img id="phone" width="214" src="${screen('phone')}">`);
  await page.evaluate(() => Promise.all(Array.from(document.images, image => image.decode())));
  const path = join(root, 'hero.png');
  await page.screenshot({path});
  console.log(path);
} finally {
  await browser?.close();
  rmSync(home, {recursive: true, force: true});
}
