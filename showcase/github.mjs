// Make the 1280x640 picture for the README, homepage and link previews.
// Pass a different cache root as argv[2]. Run replay.mjs and phone/render first.
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { chromium } from 'playwright';

const root = process.argv[2] || join(homedir(), '.cache/louiselm-showcase');
const url = path => 'data:image/png;base64,' + readFileSync(path, 'base64');
const logo = url(join(import.meta.dirname, '../assets/louiselm-logo.png'));
// Crop by moving a scaled picture inside a fixed window.
const crop = (type, file, width, x, y) => `<div class="${type}" style="background-image: url(${url(join(root, file))});
  background-size: ${width}px auto; background-position: ${-x}px ${-y}px"></div>`;
// Leave space for Chrome's SingletonSocket under scripts/with-scratch.
const home = mkdtempSync(join(tmpdir(), 'gh-'));
let browser;
try {
  browser = await chromium.launch({channel: 'chrome', env: {
    HOME: home, TMPDIR: home, XDG_RUNTIME_DIR: home, XDG_CONFIG_HOME: join(home, 'config'),
    XDG_CACHE_HOME: join(home, 'cache'), XDG_DATA_HOME: join(home, 'data'), XDG_STATE_HOME: join(home, 'state'),
  }});
  const page = await browser.newPage({offline: true, viewport: {width: 1280, height: 640}});
  await page.setContent(`<!doctype html><style>
    * { box-sizing: border-box; margin: 0 }
    body { height: 640px; padding: 24px 40px; background: #232634; color: #e5e9ff;
      font-family: "Noto Sans", sans-serif; display: grid; grid-template-rows: 318px 254px; gap: 20px }
    section { display: grid; grid-template-columns: 322px 560px 270px; gap: 24px; align-items: center }
    header { display: flex; align-items: center; gap: 14px; font-size: 40px; font-weight: 700; margin-bottom: 24px }
    header img { width: 64px; border-radius: 50% }
    h1 { font-size: 35px; line-height: 1.2; font-weight: 600 }
    .answer h1 { color: #e5c890 }
    .editor, .phone { background-repeat: no-repeat; box-shadow: 0 8px 28px #0008 }
    .editor { height: 210px; border-radius: 12px; border: 1px solid #51576d; background-color: #292c3c }
    .answer .editor { height: 126px }
    /* The rest of each Session row is cut on purpose. */
    .list { -webkit-mask-image: linear-gradient(to right, #000 88%, transparent) }
    .phone { height: 100%; border-radius: 18px; background-color: #fcfcfc }
  </style>
  <section><div><header><img src="${logo}">LouiseLM</header><h1>Run several coding Agents in Neovim.</h1></div>
    ${crop('editor list', 'neovim/waiting.png', 800, 10, 267)}${crop('phone', 'phone/sessions.png', 270, 0, 0)}</section>
  <section class="answer"><h1>Answer from your editor or your phone.</h1>
    ${crop('editor', 'neovim/permission.png', 680, 10, 244)}${crop('phone', 'phone/permission.png', 270, 0, 370)}</section>`);
  await page.evaluate(() => document.fonts.ready);
  const path = join(import.meta.dirname, '../assets/louiselm-preview.png');
  await page.screenshot({path});
  console.log(path);
} finally {
  await browser?.close();
  rmSync(home, {recursive: true, force: true});
}
