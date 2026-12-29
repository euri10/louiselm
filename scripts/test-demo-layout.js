const { test, expect } = require('@playwright/test');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');

const review = 'louiselm diff: /demo-project/lua/calculator.lua';
const firstPrompt = 'find and fix the calculator bug';
const retryPrompt = 'Try the calculator fix again.';
const checkPrompt = 'Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.';
const desktopSizes = [[1920, 1030], [1440, 900], [1280, 720]];

test('mobile and non-isolated browsers get the static tour without Neovim', async ({ page }) => {
  const runtime = [];
  page.on('request', request => {
    if (/\/runtime\/|bundle\.js/.test(request.url())) runtime.push(request.url());
  });
  await page.setViewportSize({ width: 390, height: 800 });
  await page.goto('/demo/?language=zh-CN');
  await expect(page.locator('#fallback-title')).toHaveText('阅读静态导览');
  await expect(page.locator('#guide-step')).toBeHidden();
  await expect(page.locator('#fallback-list')).toContainText('没有运行测试');
  await expect(page.locator('#fallback-list')).toContainText(':LouiselmSessionNew');
  await expect(page.locator('#profile-note')).toContainText('中文翻译');
  await expect(page.locator('#fallback-install-link')).toHaveAttribute('href', '/docs/onboarding/');
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.route('**/demo/', async route => {
    const response = await route.fetch();
    const headers = response.headers();
    delete headers['cross-origin-embedder-policy'];
    await route.fulfill({ response, headers });
  });
  await page.goto('/demo/');
  await expect(page.locator('#fallback-title')).toHaveText('Read the static tour');
  await expect(page.locator('#fallback-install-link')).toBeVisible();
  for (const text of [firstPrompt, retryPrompt, checkPrompt, ':LouiselmSessionSwitch', 'No tests ran']) {
    await expect(page.locator('#fallback-list')).toContainText(text);
  }
  await expect(page.locator('#type-action')).toBeHidden();
  expect(runtime).toEqual([]);
});

test('assistance keeps a manual draft and a second click cannot duplicate the prompt', async ({ page }) => {
  await page.goto('/demo/');
  const grid = page.locator('#grid');
  const type = page.locator('#type-action');
  await expect(type).toBeVisible({ timeout: 45000 });
  const prompt = () => page.evaluate(async () =>
    (await nvim.request('nvim_buf_get_lines', [0, -2, -1, false]))[0]);
  const prefix = await prompt();
  await grid.focus();
  await page.keyboard.press('Shift+A');
  await page.keyboard.type('my draft');
  await expect.poll(prompt).toBe(prefix + 'my draft');
  await type.click();
  await expect(grid).toBeFocused();
  expect(await prompt()).toBe(prefix + 'my draft');
  await expect(page.locator('#step-check')).toContainText('draft is unchanged');
  await page.keyboard.press('Escape');
  await page.keyboard.type(':echo 42');
  await expect(grid).toContainText(':echo 42');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':echo 42');
  await page.keyboard.press('Escape');
  expect(await prompt()).toBe(prefix + 'my draft');
  await page.locator('#reset-demo').click();
  await expect(type).toBeVisible({ timeout: 45000 });
  await type.dblclick();
  await expect(grid).toBeFocused();
  await expect.poll(prompt).toBe(prefix + firstPrompt);
  await type.click();
  await expect(grid).toBeFocused();
  expect(await prompt()).toBe(prefix + firstPrompt);
  await expect(grid).not.toContainText(review);
  await expect(page.locator('#step-progress')).toContainText('Step 1 of 7');
  for (let i = 0; i < 4; i++) await page.locator('#skip-step').click();
  await grid.focus();
  await page.keyboard.press('Escape');
  await page.keyboard.type(':echo 42');
  await expect(grid).toContainText(':echo 42');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':echo 42');
  await page.keyboard.press('Escape');
  await type.click();
  await expect(grid).toContainText(':LouiselmSessionNew');
  await expect(grid).toBeFocused();
  await page.keyboard.type('x');
  await expect(grid).toContainText(':LouiselmSessionNewx');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':LouiselmSessionNewx');
});

async function noStorage(page) {
  expect(await page.context().cookies()).toEqual([]);
  expect(await page.evaluate(async () => [
    localStorage.length, sessionStorage.length, await indexedDB.databases(), await caches.keys(),
  ])).toEqual([0, 0, [], []]);
}

function watchRequests(page) {
  const requests = [];
  const sockets = [];
  page.context().on('request', request => requests.push(request));
  page.on('websocket', socket => sockets.push(socket.url()));
  return async (marker) => {
    const artifact = process.env.LOUISELM_SITE_ARTIFACT || '_build/html';
    const { files } = JSON.parse(readFileSync(`${artifact}/demo/asset-manifest.json`));
    const paths = [];
    for (const request of requests) {
      const url = new URL(request.url());
      const headers = await request.allHeaders();
      expect(url.origin).toBe(new URL(page.url()).origin);
      expect(request.method()).toBe('GET');
      expect(request.postData()).toBeNull();
      expect(headers.authorization).toBeUndefined();
      expect(headers.cookie).toBeUndefined();
      if (marker) expect(JSON.stringify([url.href, headers])).not.toContain(marker);
      if (url.pathname !== '/demo/') {
        expect(url.pathname).toMatch(/^\/demo\//);
        expect(Object.hasOwn(files, url.pathname.slice('/demo/'.length))).toBe(true);
      }
      paths.push(url.pathname);
    }
    expect(paths).toContain('/demo/runtime/nvim.wasm');
    expect(sockets).toEqual([]);
    await noStorage(page);
    return paths;
  };
}

async function sendShown(page) {
  await page.locator('#type-action').click({ timeout: 45000 });
  await expect(page.locator('#grid')).toBeFocused();
  await page.keyboard.press('Enter');
}

const calculator = page => page.evaluate(() => nvim.request('nvim_call_function',
  ['readfile', ['/demo-project/lua/calculator.lua', 'b']]));
const sessions = page => page.evaluate(() => nvim.request('nvim_exec_lua', [`
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name:match("^louiselm://demo%-") then table.insert(names, name) end
  end
  return names`, []]));

test('an edited prompt stays local and gets guidance without a recorded answer', async ({ page }) => {
  const marker = randomUUID();
  const audit = watchRequests(page);
  await page.goto('/demo/?profile=core');
  await page.locator('#type-action').click({ timeout: 45000 });
  await expect(page.locator('#grid')).toBeFocused();
  await noStorage(page);
  await page.keyboard.type(marker);
  await page.keyboard.press('Enter');
  await expect(page.locator('#step-check')).toContainText('Use the exact prompt');
  await expect(page.locator('#grid')).toContainText(marker);
  await expect(page.locator('#grid')).not.toContainText(review);
  await expect(page.locator('#grid')).not.toContainText('Fixing your calculator');
  await sendShown(page);
  await expect(page.locator('#step-title')).toHaveText('Reject the first edit');
  await page.keyboard.press('a');
  await expect(page.locator('#completion-title')).toHaveText('You accepted the first edit');
  expect(await calculator(page)).toContain('  return left + right');
  await expect(page.locator('#grid')).not.toContainText('Fixed `lua/calculator.lua`');
  await page.locator('#replay-demo').click();
  await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
  expect(await sessions(page)).toEqual(['louiselm://demo-1']);
  expect(await calculator(page)).toContain('  return left - right');
  await expect(page.locator('#grid')).not.toContainText(marker);
  await audit(marker);
});

test('reject again, cancel and retry without an extra answer or queue pause', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const title = page.locator('#step-title');
  await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
  const original = await calculator(page);
  await sendShown(page);
  await expect(title).toHaveText('Reject the first edit');
  for (const key of ['d', 'd', ':LouiselmCancel']) {
    if (key === 'd') await page.keyboard.press(key);
    else {
      await page.keyboard.type(key);
      await page.keyboard.press('Enter');
    }
    await expect(title).toHaveText('Retry the turn');
    expect(await calculator(page)).toEqual(original);
    await sendShown(page);
    await expect(title).toHaveText('Accept the reviewed edit');
  }
  await page.keyboard.press('a');
  await expect(title).toHaveText('Open a second Session');
  await page.locator('#reset-demo').click();
  await expect(title).toHaveText('Ask about the bug', { timeout: 45000 });
  expect(await sessions(page)).toEqual(['louiselm://demo-1']);
  expect(await calculator(page)).toEqual(original);
});

test('switching early and a stale calculator buffer cannot certify a check', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const title = page.locator('#step-title');
  const grid = page.locator('#grid');
  const enterManually = async () => {
    const text = await page.locator('#step-input').innerText();
    await grid.focus();
    await page.keyboard.press(text.startsWith(':') ? 'Escape' : 'Shift+A');
    await page.keyboard.type(text);
    await page.keyboard.press('Enter');
  };
  await expect(title).toHaveText('Ask about the bug', { timeout: 45000 });
  await enterManually();
  await expect(title).toHaveText('Reject the first edit');
  await page.keyboard.press('d');
  await expect(title).toHaveText('Retry the turn');
  await enterManually();
  await expect(title).toHaveText('Accept the reviewed edit');
  await page.keyboard.press('a');
  await expect(title).toHaveText('Open a second Session');
  await enterManually();
  await expect(title).toHaveText('Check the saved fix');
  await page.keyboard.type(':LouiselmSessionSwitch');
  await page.keyboard.press('Enter');
  await expect(grid).toContainText('1: demo-1');
  await page.keyboard.press('1');
  await page.keyboard.press('Enter');
  await expect(title).toHaveText('Return to Check calculator');
  await expect(page.locator('#completion-panel')).toBeHidden();
  await enterManually();
  await expect(grid).toContainText('2: demo-2');
  await page.keyboard.press('2');
  await page.keyboard.press('Enter');
  await expect(title).toHaveText('Check the saved fix');
  await enterManually();
  await expect(title).toHaveText('Return to the first Session');
  await page.evaluate(() => nvim.request('nvim_exec_lua', [`
    local buf = vim.fn.bufnr("/demo-project/lua/calculator.lua")
    vim.api.nvim_buf_set_lines(buf, 3, 4, false, {"  return left - right"})
    vim.bo[buf].modified = false
    return true`, []]));
  expect(await calculator(page)).toContain('  return left + right');
  await expect(page.locator('#completion-title')).toHaveText('The sample has changed');
  await expect(page.locator('#completion-body')).not.toContainText('gives 5');
});

test('manual entry and a change of language still require two separate reviews', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const grid = page.locator('#grid');
  const title = page.locator('#step-title');
  await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
  await grid.focus();
  await page.keyboard.press('Shift+A');
  await page.keyboard.type(firstPrompt);
  await expect(grid).toContainText(firstPrompt);
  await expect(grid).not.toContainText(review);
  await page.keyboard.press('Enter');
  await expect(title).toHaveText('Reject the first edit');
  await page.keyboard.press('d');
  await expect(title).toHaveText('Retry the turn');
  await page.locator('[data-language="zh-CN"]').click();
  await expect(page.locator('#step-input')).toHaveText('请再次尝试修复计算器。');
  await page.locator('#type-action').click();
  await expect(grid).toBeFocused();
  await expect(grid).not.toContainText(review);
  await page.keyboard.press('Enter');
  await expect(grid).toContainText(review);
  await expect(title).toHaveText('接受审查后的修改');
});

test('Skip is not proof and changing profiles or resetting clears progress', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const progress = page.locator('#step-progress');
  await expect(page.locator('#skip-step')).toBeVisible({ timeout: 45000 });
  for (let i = 0; i < 6; i++) await page.locator('#skip-step').click();
  // The initial buffer is already active. That is not evidence of switching back.
  await page.waitForTimeout(1000);
  await expect(progress).toContainText('Step 7 of 7');
  await expect(page.locator('#step-check')).not.toContainText('Verified');
  await page.locator('#profile-enhanced').click();
  await expect(progress).toContainText('Step 1 of 7', { timeout: 45000 });
  await page.locator('#skip-step').click();
  await page.locator('#reset-demo').click();
  await expect(progress).toContainText('Step 1 of 7', { timeout: 45000 });
  await expect(page.locator('#step-check')).not.toContainText('Verified');
});

test('a late verification cannot advance past a skipped step', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  await page.locator('#type-action').click({ timeout: 45000 });
  await expect(page.locator('#grid')).toBeFocused();
  await page.keyboard.press('Enter');
  // The pending observation and all later events must leave the guide in preview.
  await page.locator('#skip-step').click();
  await expect(page.locator('#grid')).toContainText(review);
  await page.locator('#grid').focus();
  await page.keyboard.press('d');
  await expect(page.locator('#grid')).not.toContainText(review);
  await page.waitForTimeout(800);
  await expect(page.locator('#step-check')).toContainText('Preview only');
  await expect(page.locator('#completion-panel')).toBeHidden();
});

test('skipping to Retry cannot turn the first proposal into a second review', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const skip = page.locator('#skip-step');
  await skip.click({ timeout: 45000 });
  await skip.click();
  await expect(page.locator('#step-input')).toHaveText(retryPrompt);
  await page.locator('#type-action').click();
  const grid = page.locator('#grid');
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(retryPrompt);
  await page.keyboard.press('Enter');
  await expect(grid).toContainText('status=ready');
  await page.waitForTimeout(1000);
  await expect(grid).not.toContainText(review);
  await expect(page.locator('#step-title')).toHaveText('Retry the turn');
  await expect(page.locator('#step-check')).not.toContainText('Verified');
});

async function checkLayout(page, width, height) {
  await page.setViewportSize({ width, height });
  // Allow ResizeObserver, RPC and the resulting redraw to settle.
  await page.waitForTimeout(300);
  const result = await page.evaluate(() => {
    const bounds = (selector) => document.querySelector(selector).getBoundingClientRect().toJSON();
    const grid = document.getElementById('grid');
    const range = document.createRange();
    range.selectNodeContents(grid);
    return {
      viewport: [innerWidth, innerHeight],
      document: [document.documentElement.scrollWidth, document.documentElement.scrollHeight],
      guide: bounds('.demo-guide'), editor: bounds('.editor-panel'),
      grid: bounds('#grid'), content: range.getBoundingClientRect().toJSON(),
      clipped: [...document.querySelectorAll('.demo-guide *')].filter((element) => {
        const rect = element.getBoundingClientRect();
        return rect.height > 0 && (element.scrollHeight > element.clientHeight + 1 ||
          element.scrollWidth > element.clientWidth + 1 ||
          rect.bottom > document.querySelector('.demo-guide').getBoundingClientRect().bottom);
      }).map((element) => element.id || element.className),
    };
  });
  const check = (ok, message) => { if (!ok) throw new Error(`${message}: ${JSON.stringify(result)}`); };
  check(result.document[1] <= height + 1, 'document scrolls vertically');
  check(result.document[0] <= width + 1, 'document scrolls horizontally');
  check(result.guide.bottom <= result.editor.top, 'guide must be above Neovim');
  check(result.editor.bottom <= height + 1, 'terminal bottom is outside viewport');
  check(result.editor.height > height / 2, 'Neovim must receive most of the viewport');
  check(result.content.bottom <= result.grid.bottom + 1, 'rendered Neovim rows overflow');
  check(result.content.right <= result.grid.right + 1, 'rendered Neovim columns overflow');
  check(result.clipped.length === 0, 'guide content is clipped');
  check(result.content.width > 0 && result.content.height > 0, 'Neovim grid must render content');
}

for (const profile of ['core', 'enhanced']) {
  for (const language of ['en', 'zh-CN']) {
    test(`${profile} / ${language}: follow the tour through real decisions`, async ({ page }) => {
      const audit = watchRequests(page);
      await page.goto(`/demo/?profile=${profile}&language=${language}`);
      const grid = page.locator('#grid');
      const title = page.locator('#step-title');
      const english = language === 'en';
      // The grid pads double-width characters. Check the original replay text in the active buffer.
      const transcript = () => page.evaluate(async () =>
        (await globalThis.nvim.request('nvim_buf_get_lines', [0, 0, -1, false])).join('\n'));
      const submit = async (value) => {
        await expect(page.locator('#step-input')).toHaveText(value);
        await page.locator('#type-action').click();
        await expect(grid).toBeFocused();
        await expect(page.locator('#mode')).toContainText(value.startsWith(':') ? 'cmdline' : 'insert');
        await expect(page.locator('#step-check')).toContainText('Enter');
        await expect(grid).not.toContainText(review);
        if (value.startsWith(':')) await expect(grid).toContainText(value);
        else expect(await transcript()).toContain(value);
        await page.keyboard.press('Enter');
      };
      // Snacks starts on `start`: the first row, or the current Session when switching.
      const choose = async (command, position, label, start = 1) => {
        const choice = profile === 'core' ? [String(position)] :
          position === start ? [] : [position < start ? (english ? 'Up' : '上方向键') : (english ? 'Down' : '下方向键')];
        await expect(page.locator('#step-keys kbd')).toHaveText(['Enter', ...choice, 'Enter']);
        await submit(command);
        const separator = profile === 'core' ? ':' : '.';
        await expect(grid).toContainText(`${position}${separator} ${label}`);
        if (profile === 'core') {
          await page.keyboard.press(String(position));
        } else {
          const key = position < start ? 'ArrowUp' : 'ArrowDown';
          for (let step = Math.abs(position - start); step > 0; step -= 1) await page.keyboard.press(key);
        }
        await page.keyboard.press('Enter');
      };

      await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
      await expect(title).toHaveText(english ? 'Ask about the bug' : '询问代码错误');
      await expect(page.locator('#step-input-label')).toHaveText(english ? 'Type this' : '输入内容');
      await expect(page.locator('#step-keys-label')).toHaveText(english ? 'Press' : '按键');
      await expect(page.locator('#step-result-label')).toHaveText(english ? 'What happens' : '预期结果');
      await expect(page.locator('#step-focus')).toContainText('Neovim');
      await expect(page.locator('#step-keys')).toContainText(english ? 'Normal' : '普通模式');
      await expect(page.locator('#step-keys kbd')).toHaveText(['Shift+A', 'Enter']);
      await expect(page.locator('#step-result')).toContainText(english ? 'review' : '审查');
      const original = await calculator(page);
      expect(original).toContain('  return left - right');
      expect(await transcript()).toContain('Muse Ember 1.1 Free');
      await expect(page.locator('#demo-summary')).toContainText('OpenCode 2.7.0');
      await expect(page.locator('#demo-summary')).toContainText('Muse Ember 1.1 Free');
      await expect(page.locator('#demo-summary')).toContainText(english ? 'No Agent is connected' : '未连接 Agent');
      await submit(english ? firstPrompt : '查找并修复计算器错误。');
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Reject the first edit' : '拒绝第一次修改');
      await expect(page.locator('#type-action')).toBeHidden();
      await expect(page.locator('#step-input')).toBeHidden();
      await expect(page.locator('#step-keys kbd')).toHaveText('d');
      await page.keyboard.press('d');
      await expect(title).toHaveText(english ? 'Retry the turn' : '重试这一轮');
      await expect(page.locator('#step-keys kbd')).toHaveText(['Shift+A', 'Enter']);
      await expect(grid).not.toContainText(review);
      expect(await calculator(page)).toEqual(original);

      await expect.poll(transcript).toContain(english
        ? 'Fixing your calculator bug — reading the module to locate the fault.' : '正在修复计算器错误。');
      expect(await transcript()).toContain(english ? 'Recorded excerpt' : '中文翻译');
      expect(await transcript()).toContain('Muse Ember 1.1 Free');
      await submit(english ? retryPrompt : '请再次尝试修复计算器。');
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Accept the reviewed edit' : '接受审查后的修改');
      await expect(page.locator('#type-action')).toBeHidden();
      await expect(page.locator('#step-input')).toBeHidden();
      await expect(page.locator('#step-keys kbd')).toHaveText('a');
      expect(await calculator(page)).toEqual(original);
      await page.keyboard.press('a');
      await expect(title).toHaveText(english ? 'Open a second Session' : '打开第二个 Session');
      const fixed = original.map(line => line.replace('left - right', 'left + right'));
      expect(await calculator(page)).toEqual(fixed);
      expect(await transcript()).toContain(english ? 'Retrying the fix' : '重新尝试修复');
      expect(await transcript()).toContain(english ? 'Fixed `lua/calculator.lua`' : '已修复 `lua/calculator.lua`');
      await expect(page.locator('#step-check')).toContainText('return left + right');
      await submit(':LouiselmSessionNew');
      await expect(title).toHaveText(english ? 'Check the saved fix' : '核对已保存的修复');
      expect(await transcript()).toContain('OpenCode/replay-2');
      expect(await transcript()).not.toContain('OpenCode/replay-1');
      for (const [width, height] of desktopSizes) await checkLayout(page, width, height);
      await submit(english ? checkPrompt
        : '阅读 lua/calculator.lua 和 tests/calculator_spec.lua。已保存的代码满足 add(2, 3) == 5 吗？请简要说明。不要编辑文件或运行命令。');
      await expect(title).toHaveText(english ? 'Return to the first Session' : '返回第一个 Session');
      await expect.poll(transcript).toContain(english ? 'Checking your calculator' : '正在检查计算器');
      expect(await transcript()).toContain(english ? '`add(2, 3)` returns `5`' : '`add(2, 3)` 返回 `5`');
      await expect(page.locator('#step-check')).toContainText(english ? 'ran no tests' : '没有运行测试');
      await expect(page.locator('#completion-panel')).toBeHidden();
      await choose(':LouiselmSessionSwitch', 1, 'demo-1 · Fix calculator', 2);
      await expect(grid).toContainText('louiselm://demo-1');
      await expect(page.locator('#completion-panel')).toBeVisible();
      await expect(page.locator('#completion-title')).toContainText(english ? 'second Session' : '第二个 Session');
      await expect(page.locator('#completion-body')).toContainText(english ? 'ran no tests' : '没有运行测试');
      await expect(page.locator('#completion-install-link')).toHaveAttribute('href', '/docs/onboarding/');
      expect(await calculator(page)).toEqual(fixed);
      for (const [width, height] of desktopSizes) await checkLayout(page, width, height);
      const paths = await audit();
      expect(paths.includes('/demo/vendor-bundle.js')).toBe(profile === 'enhanced');
      await page.locator('#replay-other-profile').click();
      await expect(page.locator('#step-title')).toHaveText(english ? 'Ask about the bug' : '询问代码错误', { timeout: 45000 });
      expect(await calculator(page)).toEqual(original);
      expect(await transcript()).toContain('OpenCode/replay-1');
      expect(await transcript()).not.toContain('left + right');
      expect(await sessions(page)).toEqual(['louiselm://demo-1']);
    });

    test(`${profile} / ${language}: every guide state fits at desktop sizes`, async ({ page }) => {
      const response = await page.goto(`/demo/?profile=${profile}&language=${language}`);
      expect(response.headers()['cross-origin-opener-policy']).toBe('same-origin');
      expect(response.headers()['cross-origin-embedder-policy']).toBe('require-corp');
      await page.waitForFunction(() => ['ready', 'failed'].includes(globalThis.__louiselmDemo?.phase), null, { timeout: 45000 });
      const state = await page.evaluate(() => globalThis.__louiselmDemo);
      expect(state.phase, state.error || 'demo startup').toBe('ready');
      expect(state.initialBuffer).toMatch(/^louiselm:\/\/demo-/);
      // Check preview separately. Only the journey above can prove completion.
      for (let expected = 0; expected <= 7; expected += 1) {
        const step = await page.evaluate(() => globalThis.__louiselmDemo.step);
        if (step !== expected) throw new Error(`Expected guide step ${expected}, got ${step}`);
        if (expected < 7) {
          for (const field of ['focus', 'keys', 'result', 'check']) {
            await expect(page.locator(`#step-${field}`)).toHaveText(/\S/);
          }
          await expect(page.locator('#step-input')).toBeVisible({ visible: ![1, 3].includes(expected) });
        }
        for (const [width, height] of desktopSizes) {
          await test.step(`guide ${expected + 1}/8 at ${width}x${height}`, async () => {
            await checkLayout(page, width, height);
          });
        }
        if (expected < 7) await page.locator('#skip-step').click();
      }
      await expect(page.locator('#completion-panel')).toBeVisible();
      await expect(page.locator('#completion-body')).toContainText(language === 'en' ? 'skipped' : '跳过');
    });
  }
}
