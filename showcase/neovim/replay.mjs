import assert from 'node:assert/strict';
import { once } from 'node:events';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { homedir, hostname, userInfo } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { parseArgs } from 'node:util';
import { answer, enroll, startReceiver } from '../film/receiver.mjs';
import { capture, openTerminal, privateEnv, startEditor } from './terminal.mjs';
import { chromium } from 'playwright';

// Run with Node 24, util-linux script, Chrome and the repo's pinned Playwright.
// --step waits for a line on stdin after each picture. --external leaves the
// decision to another responder. Only the film launcher connects a phone.
const {values} = parseArgs({options: {step: {type: 'boolean'}, external: {type: 'boolean'}, film: {type: 'boolean'}}});
const output = process.env.SHOWCASE_OUTPUT || join(homedir(), '.cache/louiselm-showcase/neovim');
const grid = {cols: 90, rows: 23};
// The RPC socket must also fit when a caller has a long TMPDIR.
const home = mkdtempSync('/tmp/checkout-');
const cwd = values.film ? '/run/checkout' : join(home, 'checkout');
const env = privateEnv(home);
const cues = new Map(['assigned', 'workers', 'review'].map(name => [name, Promise.withResolvers()]));
const server = createServer({allowHalfOpen: true}, socket => {
  socket.unref();
  let name = '';
  socket.on('data', part => name += part);
  socket.on('end', () => cues.get(name).resolve(socket));
});
let browser, editor, exited, drained, input, service, pairing;
try {
  if (values.film) service = startReceiver(env);
  mkdirSync(cwd);
  if (service) pairing = await enroll(service, env, cwd);
  mkdirSync(output, { recursive: true });
  server.listen(join(home, 'cues'));
  await once(server, 'listening');
  browser = await chromium.launch({channel: 'chrome', env, args: ['--allow-file-access-from-files']});
  const page = await openTerminal(browser, home, grid);
  ({editor, exited, drained} = startEditor(page, env, cwd, grid));
  if (values.step) input = createInterface({input: process.stdin});
  const steps = input?.[Symbol.asyncIterator]();
  const keys = s => editor.stdin.write(s);
  const command = name => keys('\x1b:Louiselm' + name + '\r');
  async function see(...parts) {
    await page.waitForFunction(parts => parts.every(part => screenText().includes(part)), parts, {timeout: 10000})
      .catch(error => { throw Error('Expected ' + parts.join(', '), {cause: error}); });
  }
  async function frame(name, ...parts) {
    await see(...parts);
    // Slanted glyphs can extend past the terminal cell and lose their last stroke.
    assert(!await page.evaluate(() => {
      for (let y = 0; y < term.rows; y++) {
        const line = term.buffer.active.getLine(y);
        for (let x = 0; x < term.cols; x++) {
          if (line.getCell(x).isItalic()) return true;
        }
      }
      return false;
    }), 'italic terminal text in ' + name);
    const text = await page.evaluate(() => screenText());
    if (name !== 'approve') assert(text.includes('ACP options: Model=Demo Model'), 'missing Model in ' + name);
    if (!name.startsWith('type') && name !== 'approve') {
      assert(text.includes('Telemetry: context='), 'missing usage in ' + name);
    }
    const visible = name === 'approve' ? text.replace('"/run/checkout"', '') : text;
    const unsafe = visible.replace(/\b(?:n\/a|demo\/(?:a|b|checkout)|context=(?:320|480|640)\/8000|3\/3)\b/g, '');
    assert(!/[\\/@]|[a-f0-9]{12,}|session-(?![123]\b)/i.test(unsafe), 'unexpected path or ID in ' + name);
    for (const word of [homedir(), hostname(), userInfo().username]) {
      assert(!text.includes(word), 'private text in ' + name);
    }
    const png = await capture(page);
    assert((await page.evaluate(() => screenText())) === text, 'terminal changed during ' + name);
    const path = join(output, name + '.png');
    writeFileSync(path, png);
    if (!name.startsWith('type')) console.log(path);
    if (steps && (await steps.next()).done) throw Error('replay interrupted');
  }
  async function gate(name) {
    return Promise.race([cues.get(name).promise, new Promise((_, reject) =>
      setTimeout(() => reject(Error(name)), 8000).unref())]);
  }
  async function selectRow(move, label) {
    keys(move);
    await page.waitForFunction(label => term.buffer.active.getLine(term.buffer.active.cursorY)
      .translateToString(true).includes(label), label, {timeout: 5000});
  }
  async function highlightSession(move, label) {
    command('SessionSwitch');
    await see('louiselm session', 'session-3', '3/3');
    await selectRow(move, label);
  }
  const task = 'Double clicks place two orders. Fix and test.';
  await see('Your turn', 'session-1');
  command('SessionRename');
  await see('louiselm session name:');
  keys('Coordinator\r');
  await see('Coordinator');
  keys('\x1bA');
  if (values.film) {
    for (let i = 1; i <= task.length; i++) {
      keys(task[i - 1]);
      await page.waitForFunction(prefix => {
        const {cursorX, cursorY} = term.buffer.active;
        return cursorX === prefix.length &&
          term.buffer.active.getLine(cursorY).translateToString(false).startsWith(prefix);
      }, '> ' + task.slice(0, i), {timeout: 5000});
      await frame('type' + i, 'Coordinator');
    }
  } else keys(task);
  keys('\r');
  const parent = await gate('assigned');
  command('ReviewAssignments');
  await see('Approve and launch');
  keys('G');
  await see('Worker 2', 'Check that two clicks place one order.');
  if (values.film) await frame('approve', 'Approve and launch', 'Worker 1', 'Worker 2');
  keys('A');
  const workers = await gate('workers');
  parent.end('+');
  await frame('started', task, 'I started two Sessions.', '… Fix', '… Tests');
  workers.end('+');
  await see('! Tests', '● Fix');
  await highlightSession('G', 'session-3 · Tests');
  await frame('waiting', task, 'session-1 · Coordinator', 'session-2 · Fix', 'session-3 · Tests',
    'Permission needed', 'demo/checkout', 'demo/a', 'demo/b');
  keys('\r');
  // The full command comes first. q opens the choices and answers nothing.
  await see('q/Esc: choices', 'npm test -- checkout');
  keys('q');
  await see('Allow once', 'Reject', 'View request details', '3/3');
  if (!values.external && !values.film) await selectRow('j', 'Allow once');
  await frame('permission', 'display=Permission needed', 'session-3] Tests · Permission: npm test -- checkout', 'Allow once', 'Reject',
    'Check that two clicks place one order.');
  async function tests() {
    await frame('tests', '✓ npm test -- checkout', 'Two clicks now place one order. 12 tests passed.', 'Your turn');
    assert(!(await page.evaluate(() => screenText().includes('Allow once'))), 'permission still visible');
  }
  if (values.film) {
    await answer(pairing, output, async () => {
      await see('Permission needed', 'Allow once', 'Reject');
      assert(!existsSync(join(home, 'answers')), 'selection sent an early answer');
    }, tests);
  } else if (values.external) {
    console.error('Waiting for an external answer in the isolated editor', join(home, 'editor'));
    await page.waitForFunction(() => !screenText().includes('Allow once'), null, {timeout: 0});
  } else {
    keys('\r');
  }
  if (!values.film) await tests();
  await highlightSession('k', 'session-2 · Fix');
  keys('\r');
  await frame('fix', 'Fix · session-2', 'Added a check that stops a second order while the first is pending.', 'Your turn');
  await highlightSession('gg', 'session-1 · Coordinator');
  keys('\r');
  await see('I started two Sessions.');
  (await gate('review')).end('+');
  await frame('review', task, 'Reviewed both results. Two clicks now place one order.', 'Your turn');
  keys('\x1b:qa!\r');
  assert.equal((await exited)[0], 0);
  assert.equal(readFileSync(join(home, 'answers'), 'utf8'), 'once\n', 'expected exactly one permission answer');
} finally {
  input?.close();
  if (editor && editor.exitCode === null) {
    editor.kill();
    await exited;
  }
  if (service && service.exitCode === null && !service.signalCode) {
    service.kill();
    await once(service, 'exit');
  }
  server.close();
  try {
    await drained;
  } finally {
    await browser?.close();
    rmSync(home, {recursive: true, force: true});
  }
}
