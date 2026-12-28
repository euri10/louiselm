// The disposable editor and terminal shared by the checkout replay and the tour pictures.
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { globSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export const root = resolve(import.meta.dirname, '../..');
export const margin = 16;
// Resolve an asdf shim before dropping the caller's HOME and PATH.
const bin = execFileSync('which', ['nvim'], {encoding: 'utf8'}).trim();
const nvim = bin.endsWith('/shims/nvim') ? execFileSync('asdf', ['which', 'nvim'], {encoding: 'utf8'}).trim() : bin;

export function privateEnv(home) {
  return {
    HOME: home, XDG_RUNTIME_DIR: home, XDG_STATE_HOME: join(home, 'state'),
    XDG_CONFIG_HOME: join(home, 'config'), XDG_CACHE_HOME: join(home, 'cache'),
    XDG_DATA_HOME: join(home, 'data'), TMPDIR: home, LANG: 'C.UTF-8',
    PATH: dirname(nvim) + ':/usr/bin:/bin', TERM: 'xterm-256color', COLORTERM: 'truecolor',
    SHOWCASE_ROOT: root,
    SHOWCASE_THEME: join(homedir(), '.local/share/nvim/site/pack/core/opt/nvim'),
  };
}

export async function openTerminal(browser, home, grid) {
  const page = await browser.newPage({offline: true, viewport: {width: 1300, height: 900}, deviceScaleFactor: 2});
  // Use the terminal shipped in Playwright's trace viewer. Feed it the real
  // PTY stream, including cursor motion, colors, borders and wide cells.
  const viewer = join(root, 'node_modules/playwright-core/lib/vite/traceViewer');
  const html = join(home, 'terminal.html');
  writeFileSync(html, `<body style="margin:${margin}px;background:#303446">`);
  await page.goto(pathToFileURL(html).href);
  await page.addStyleTag({path: globSync(join(viewer, 'xtermModule*.css'))[0]});
  await page.evaluate(async ({url, grid}) => {
    const { Terminal } = (await import(url)).default;
    const term = window.term = new Terminal({
      ...grid, fontSize: 20, letterSpacing: -2, scrollback: 0,
      fontFamily: '"Noto Sans Mono"',
      theme: {background: '#303446'},
    });
    term.open(document.body);
    term.focus();
    window.screenText = () => Array.from({length: term.rows}, (_, i) =>
      term.buffer.active.getLine(i).translateToString(true)).join('\n');
  }, {
    grid, url: pathToFileURL(globSync(join(viewer, 'assets/xtermModule-*.js'))[0]).href});
  return page;
}

export function startEditor(page, env, cwd, grid) {
  const editor = spawn('script', ['-qefc',
    `stty rows ${grid.rows} cols ${grid.cols}; exec nvim -n -i NONE --noplugin --listen "$XDG_RUNTIME_DIR/editor" -u "$SHOWCASE_ROOT/showcase/neovim/init.lua"`,
    '/dev/null'], {env, cwd, stdio: ['pipe', 'pipe', 'inherit']});
  const exited = once(editor, 'exit');
  editor.stdout.setEncoding('utf8');
  const drained = (async () => {
    for await (const data of editor.stdout) {
      await page.evaluate(s => new Promise(done => term.write(s, done)), data);
    }
  })();
  return {editor, exited, drained};
}

export async function capture(page) {
  const {width, height} = await page.locator('.xterm-screen').boundingBox();
  return page.screenshot({clip: {x: 0, y: 0, width: width + margin * 2, height: height + margin * 2}});
}
