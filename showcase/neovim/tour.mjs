// Pictures of one Session: a reviewed edit, a Handoff and the phone setup.
// Run node showcase/neovim/tour.mjs. Agents, limits and the phone are invented.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, hostname, userInfo } from 'node:os';
import { join } from 'node:path';
import { chromium } from 'playwright';
import { capture, openTerminal, privateEnv, startEditor } from './terminal.mjs';

const output = process.env.SHOWCASE_OUTPUT || join(homedir(), '.cache/louiselm-showcase/tour');
const grid = {cols: 90, rows: 30};
const home = mkdtempSync('/tmp/tour-');
// The folder name is visible, so keep it short and the same in every run.
// Refuse to start if it exists. Never reuse or remove another folder.
const cwd = '/tmp/shop';
const env = {...privateEnv(home), SHOWCASE_TOUR: join(home, 'phone')};
let browser, session, made = false;
try {
  mkdirSync(cwd);
  made = true;
  writeFileSync(join(cwd, 'checkout.js'), 'button.onclick = () => placeOrder();\n');
  mkdirSync(env.SHOWCASE_TOUR);
  mkdirSync(output, {recursive: true});
  browser = await chromium.launch({channel: 'chrome', env, args: ['--allow-file-access-from-files']});
  const page = await openTerminal(browser, home, grid);
  session = startEditor(page, env, cwd, grid);
  const keys = s => session.editor.stdin.write(s);
  async function see(...parts) {
    await page.waitForFunction(parts => parts.every(part => screenText().includes(part)), parts, {timeout: 5000})
      .catch(async () => { throw Error('Expected ' + parts.join(', ') + '\n' + await page.evaluate(() => screenText())); });
  }
  async function frame(name, ...parts) {
    await see(...parts);
    const text = await page.evaluate(() => screenText());
    for (const word of [homedir(), hostname(), userInfo().username]) {
      assert(!text.includes(word), 'private text in ' + name);
    }
    const png = await capture(page);
    const path = join(output, name + '.png');
    writeFileSync(path, png);
    console.log(path);
  }
  await see('1: claude', '2: codex');
  keys('2\r');
  await see('Your turn', 'codex');
  keys('\x1bA');
  keys('Stop the second order on a double click.\r');
  await frame('edit', 'louiselm diff', '+  button.disabled = true;');
  keys('a');
  await see('The button now switches off', 'Your turn');
  keys('\x1b:LouiselmHandOff\r');
  await frame('handoff', 'louiselm handoff target', 'codex', 'claude', 'limits');
  keys('\x1b');
  await page.waitForFunction(() => !screenText().includes('handoff target'), null, {timeout: 5000});
  keys(':LouiselmPhone\r');
  await see('Phones', 'Pair phone');
  keys('\r');
  await frame('phone-pair', 'Scan QR code', 'Step 1 of 4');
  keys('\x1b');
  await page.waitForFunction(() => !screenText().includes('Scan QR code'), null, {timeout: 5000});
  keys(':LouiselmPhone\r');
  await see('My phone');
  keys('j\r');
  await see('Review choices');
  keys('jj\r');
  await see('[ ] Operate Sessions');
  keys('j ');
  await see('[x] Operate Sessions');
  keys('\r');
  await frame('phone-access', 'Choose access', 'Step 2 of 4', 'Operate Sessions');
  keys('\r');
  await see('Start approval now');
  keys('s');
  await frame('phone-compare', 'Compare codes', 'Step 3 of 4');
  keys('approve\r');
  await frame('phone-ready', 'Ready', 'Step 4 of 4');
  keys('\x1b');
  await page.waitForFunction(() => !screenText().includes('Step 4 of 4'), null, {timeout: 5000});
  keys(':qa!\r');
  const late = new Promise((_, reject) => setTimeout(() => reject(Error('Neovim did not exit')), 5000).unref());
  assert.equal((await Promise.race([session.exited, late]))[0], 0);
} finally {
  if (session?.editor.exitCode === null) {
    session.editor.kill();
    await session.exited;
  }
  await session?.drained.catch(() => {});
  await browser?.close();
  if (made) rmSync(cwd, {recursive: true, force: true});
  rmSync(home, {recursive: true, force: true});
}
