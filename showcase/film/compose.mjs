import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { copyFileSync, globSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { chromium } from 'playwright';

const frames = process.env.SHOWCASE_OUTPUT;
const output = join(homedir(), '.cache/louiselm-showcase/film');
const home = join(frames, 'browser');
mkdirSync(home, {recursive: true});
const browser = await chromium.launch({channel: 'chrome', env: {
  HOME: home, TMPDIR: home, XDG_RUNTIME_DIR: home, XDG_CONFIG_HOME: join(home, 'config'),
  XDG_CACHE_HOME: join(home, 'cache'), XDG_DATA_HOME: join(home, 'data'), XDG_STATE_HOME: join(home, 'state'),
}});
const fps = 25;
const list = [];
let duration = 0;
const png = name => 'data:image/png;base64,' + readFileSync(join(frames, name + '.png'), 'base64');
try {
  const page = await browser.newPage({offline: true, viewport: {width: 900, height: 540}, deviceScaleFactor: 2});
  await page.setContent(`<!doctype html><style>
    body { margin: 0; background: #232634; color: #e5e9ff; font: 600 15px "Noto Sans" }
    header, main { margin: auto; width: 864px; display: flex; align-items: center; justify-content: space-between }
    header { height: 46px; color: #babbf1 }
    span { color: #c6d0f5; font-weight: 500 }
    main { height: 414px; background: #303446; border-radius: 12px; overflow: hidden }
    #terminal { width: 100%; height: 100%; object-fit: cover; object-position: center top }
    #phone { display: none; height: 100%; object-fit: cover; width: 250px }
    .both #phone { display: block; border-radius: 12px }
    .both #terminal { width: 614px; object-fit: contain; object-position: center }
    .approve #terminal, .waiting #terminal { object-fit: contain; object-position: center top; height: 105%; align-self: flex-start }
    #tap { position: absolute; width: 18px; height: 18px; transform: translate(-50%, -50%);
      border: 3px solid #2066dc; background: #2066dc55; border-radius: 50%; box-shadow: 0 0 0 2px white }
    footer { line-height: 80px; text-align: center; font-size: 26px; font-weight: 600 }
  </style><header>LouiseLM<span></span></header>
  <main><img id="terminal"><img id="phone"></main>
  <div id="tap" hidden></div><footer></footer>`);
  async function scene(name, count, caption, desktop, phone, tap) {
    await page.evaluate(async ({caption, desktop, left, right, phone}) => {
      document.querySelector('span').textContent = phone ? 'Neovim  +  Android' : 'Neovim';
      document.querySelector('main').className = phone ? 'both' : desktop;
      document.querySelector('footer').textContent = caption;
      const terminal = document.querySelector('#terminal');
      terminal.src = left;
      await terminal.decode();
      if (right) {
        const app = document.querySelector('#phone');
        app.style.objectPosition = phone === 'sessions' ? 'top' : 'bottom';
        app.src = right;
        await app.decode();
      }
    }, {caption, desktop, phone, left: png(desktop), right: phone && png('phone/' + phone)});
    async function hold(file, ticks) {
      await page.screenshot({path: join(frames, file)});
      list.push('file ' + file, 'duration ' + ticks / fps);
      duration += ticks;
    }
    if (!name.startsWith('type')) console.log(name, duration / fps);
    const marker = page.locator('#tap');
    await marker.evaluate(dot => dot.hidden = true);
    await hold('scene-' + name + '.png', tap ? count - 8 : count);
    if (tap) {
      await marker.evaluate((dot, [x, y]) => {
        dot.style.left = x + 'px';
        dot.style.top = y + 'px';
        dot.hidden = false;
      }, tap);
      await hold('tap-' + name + '.png', 8);
    }
  }

  const letters = globSync(join(frames, 'type*.png')).length;
  assert(letters > 0);
  for (let i = 1; i <= letters; i++) {
    // Pause at the first period, then let the complete request sit before Enter.
    const hold = i === letters ? 20 : i === 31 ? 7 : [2, 3, 2, 1, 2, 3, 4, 1, 2][i % 9];
    await scene('type' + i, hold, 'Give the Coordinator one task in Neovim.', 'type' + i);
  }
  assert(duration >= 4 * fps && duration <= 5 * fps, 'typing should take 4–5 seconds');
  await scene('approve', 68, 'Press A to approve both assignments.', 'approve');
  await scene('started', 46, 'Fix and Tests start in separate Sessions.', 'started');
  await scene('waiting', 54, 'The Tests Session needs permission.', 'waiting');
  await scene('sessions', 51, 'Open Tests on the phone.', 'permission', 'sessions', [780, 124]);
  await scene('request', 51, 'Check the command.', 'permission', 'request');
  await scene('allow', 34, 'Choose “Allow once”.', 'permission', 'request', [764, 319]);
  await scene('answer', 40, 'Tap “Answer”.', 'permission', 'permission', [852, 432]);
  await scene('tests', 68, 'Neovim continues on its own.', 'tests');
  await scene('fix', 47, 'The fix blocks the second order.', 'fix');
  await scene('review', 81, 'The Coordinator reviews both results.', 'review');
  list.push('file scene-review.png');
} finally {
  await browser.close();
}
writeFileSync(join(frames, 'scenes.txt'), list.join('\n') + '\n');
console.log(duration / fps, 'seconds');
function encode(name, options) {
  execFileSync('ffmpeg', ['-loglevel', 'error', '-nostdin', '-y', '-f', 'concat', '-i', 'scenes.txt',
    '-vf', 'fps=' + fps, '-frames:v', String(duration), '-an', '-pix_fmt', 'yuv420p',
    '-threads', '4', ...options, name], {cwd: frames, stdio: 'inherit'});
}
encode('film.mp4', ['-c:v', 'libx264', '-crf', '16', '-tune', 'stillimage', '-movflags', '+faststart']);
encode('film.webm', ['-fflags', '+bitexact', '-c:v', 'libvpx-vp9', '-b:v', '0', '-crf', '36', '-g', '750', '-row-mt', '1', '-cpu-used', '4']);
mkdirSync(output, {recursive: true});
copyFileSync(join(frames, 'scene-answer.png'), join(output, 'poster.png'));
copyFileSync(join(frames, 'film.mp4'), join(output, 'film.mp4'));
if (statSync(join(frames, 'film.webm')).size < statSync(join(frames, 'film.mp4')).size) {
  copyFileSync(join(frames, 'film.webm'), join(output, 'film.webm'));
}
console.log(output);
