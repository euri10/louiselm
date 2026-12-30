import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { chromium } from 'playwright';
import { openTerminal, privateEnv, root } from '../neovim/terminal.mjs';

const check = process.argv[2] === '--check';
if (process.argv.length !== (check ? 3 : 2)) {
  throw new Error('Usage: node showcase/blog/render.mjs [--check]');
}

if (!existsSync('.beads/beads.db')) throw new Error('Run from a LouiseLM checkout with an existing Beads database.');

// Keep only the title, ID and status in view. The rest of the issue is private.
const grid = {cols: 42, rows: 9};
const issue = 'louiselm-hqlcl';
const file = join(root, 'blog/post-managing-coding-agents/task-card.png');
// Leave space for Chrome's socket name inside scripts/with-scratch.
const home = mkdtempSync(join(tmpdir(), 'br-'));
let browser, editor, exited, drained;
try {
  const env = privateEnv(home);
  env.PATH += ':' + dirname(execFileSync('which', ['br'], {encoding: 'utf8'}).trim());
  browser = await chromium.launch({channel: 'chrome', env, args: ['--allow-file-access-from-files']});
  const page = await openTerminal(browser, home, grid);
  editor = spawn('script', ['-qefc',
    `stty rows ${grid.rows} cols ${grid.cols}; exec nvim -n -i NONE -u NONE -S "$SHOWCASE_ROOT/showcase/blog/init.lua" -c LouiselmChat`,
    '/dev/null'], {env, stdio: ['pipe', 'pipe', 'inherit']});
  exited = once(editor, 'exit');
  editor.stdout.setEncoding('utf8');
  drained = (async () => {
    for await (const chunk of editor.stdout) {
      await page.evaluate(data => new Promise(done => term.write(data, done)), chunk);
    }
  })();
  const see = text => page.waitForFunction(t => screenText().includes(t), text, {timeout: 10000});
  await see('louiselm session options');
  editor.stdin.write('\x1b');
  await see('Ready · Normal');
  editor.stdin.write('A' + issue);
  await see(issue);
  // The ID stays in the unsent draft. The inspector reads the issue through br.
  editor.stdin.write('\x1b:LouiselmInspectBead\r');
  await see('Status: closed');

  const screen = await page.evaluate(() => screenText());
  // Check every row in the crop without logging potentially private text.
  const lines = screen.split('\n').slice(1, -1).map(line => line.slice(2));
  const expected = [
    '# Resume after an Agent crash says',
    'Your turn but the Session cannot send',
    '',
    `ID: ${issue}`,
    'Status: closed',
  ];
  if (lines.length !== expected.length + 2 || !/^╭─+ Beads ─+╮$/.test(lines[0]) ||
      !/^╰─+╯$/.test(lines.at(-1)) ||
      expected.some((text, i) => lines[i + 1] !== '│' + text.padEnd(grid.cols - 4) + '│')) {
    throw new Error('The Beads window changed. Review it before saving a public screenshot.');
  }
  const box = await page.locator('.xterm-screen').boundingBox();
  const col = box.width / grid.cols, row = box.height / grid.rows;
  const png = await page.screenshot({clip: {
    x: box.x + 2 * col, y: box.y + row, width: box.width - 2 * col, height: box.height - 2 * row,
  }});
  if (screen !== await page.evaluate(() => screenText())) throw new Error('The terminal changed during capture.');
  if (check) {
    if (!png.equals(readFileSync(file))) throw new Error('task-card.png differs from the real inspector.');
  } else {
    writeFileSync(file, png);
  }
} finally {
  try {
    if (editor && editor.exitCode === null) {
      editor.stdin.write('\x1b:qa!\r');
      const timer = setTimeout(() => editor.kill(), 2000);
      await exited;
      clearTimeout(timer);
    }
    await drained;
  } finally {
    await browser?.close();
    rmSync(home, {recursive: true, force: true});
  }
}
