const { test, expect } = require('@playwright/test');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');

const review = 'louiselm diff: /demo-project/lua/calculator.lua';
const firstPrompt = 'find and fix the calculator bug';
const retryPrompt = 'Try the calculator fix again.';
const checkPrompt = 'Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.';
const desktopSizes = [[1920, 1030], [1440, 900], [1280, 720]];
// Approved complete English prompts, louiselm-bsca8.3 #11280.
const coordinate = `Use the louiselm-sessions skill. Coordinate two LouiseLM Sessions, Fix and Tests. Propose both assignments together for my review before starting either worker. Do not use built-in helpers.

Use OpenCode and explicitly select opencode/muse-ember-1.1-free for both workers. Verify your identity using OPENCODE_SESSION_ID and session.identity(). Use scripts/session-control.

Fix should correct the addition bug in lua/calculator.lua only. Tests should run the existing test on the saved fix using nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua without editing anything.

Give me the assignment review command. After approval, collect both reports and review the result. Start each worker only once.`;
const followup = 'Check calc-fix and calc-tests. Read both final reports and review the result. Do not start new workers.';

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
  await expect(page.locator('#fallback-list')).toContainText('测试通过了');
  await expect(page.locator('#fallback-list')).toContainText('Coordinator 只阅读了两份报告和两个文件');
  await expect(page.locator('#fallback-list')).toContainText('用户又发送了一条消息');
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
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
  for (const text of [firstPrompt, retryPrompt, checkPrompt, ':LouiselmSessionSwitch', 'No tests ran',
    coordinate, ':LouiselmReviewAssignments', 'the test once on the saved fix. It passed', followup, 'Independent review confirms']) {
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

test('typing with i works, and other text gets a visible answer in Neovim', async ({ page }) => {
  await page.goto('/demo/');
  const grid = page.locator('#grid');
  await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
  await grid.click();
  await page.keyboard.press('i');
  await page.keyboard.type('fix the calculator bug');
  await page.keyboard.press('Enter');
  await expect(grid).toContainText('There is no recorded reply for this text');
  await expect(grid).toContainText(firstPrompt);
  await expect(grid).not.toContainText(review);
  await page.keyboard.press('Escape');
  await page.keyboard.press('i');
  await page.keyboard.type(firstPrompt);
  await page.keyboard.press('Enter');
  await expect(grid).toContainText(review);
});

for (const profile of ['core', 'enhanced']) for (const language of ['en', 'zh-CN']) {
  test(`exercise 2 accepts a request entered by hand in ${profile}, ${language}`, async ({ page, context }) => {
    await context.grantPermissions(['clipboard-read', 'clipboard-write']);
    await page.goto(`/demo/?exercise=2&profile=${profile}&language=${language}`);
    const input = page.locator('#step-input');
    const check = page.locator('#step-check');
    await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
    await expect(page.locator('#step-input-label')).toHaveText(language === 'en' ? 'Request' : '请求');
    const request = await input.textContent();
    const enter = async (text) => {
      // The page reads single keys, so only a paste can enter Chinese text.
      if (language === 'en') await page.keyboard.type(text);
      else {
        await page.evaluate(value => navigator.clipboard.writeText(value), text);
        await page.keyboard.press('Control+Shift+V');
      }
    };
    await page.locator('#grid').click();
    await page.keyboard.press('i');
    // Enter after the first paragraph sends only that part.
    await enter(request.split('\n\n')[0]);
    await page.keyboard.press('Enter');
    await expect(check).toContainText(language === 'en' ? 'Enter sent only one part' : '只发送了一部分');
    await expect(input).toHaveText(request);
    // A copy from the page has single line breaks. Typed text has none.
    await enter(request.replace(/\n+/g, language === 'en' ? ' ' : '\n'));
    await page.keyboard.press('Enter');
    await expect(input).toHaveText(':LouiselmReviewAssignments');
  });
}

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

test('the Coordinator waits for approval and leaves edited input in this tab', async ({ page }) => {
  const marker = randomUUID();
  const audit = watchRequests(page);
  await page.goto('/demo/?exercise=2&profile=core');
  const title = page.locator('#step-title');
  const grid = page.locator('#grid');
  const type = page.locator('#type-action');
  await expect(type).toBeVisible({ timeout: 45000 });
  await expect(page.locator('#step-input')).toHaveText(coordinate);
  await noStorage(page);
  await type.click();
  await expect(grid).toBeFocused();
  await page.keyboard.type(marker);
  await page.keyboard.press('Enter');
  await expect(page.locator('#step-check')).toContainText('Use the exact prompt');
  for (const key of ['q', 'R', 'Reset']) {
    if (key !== 'R') await sendShown(page);
    await expect(page.locator('#step-input')).toHaveText(':LouiselmReviewAssignments');
    await sendShown(page);
    await expect(title).toHaveText('Review both assignments');
    await expect(grid).toContainText('Fix');
    await expect(grid).toContainText('Tests');
    expect(await sessions(page)).toEqual(['louiselm://demo-1']);
    if (key === 'Reset') break;
    await page.keyboard.press(key);
    await expect(page.locator('#step-input')).toHaveText(key === 'q' ? ':LouiselmReviewAssignments' : coordinate);
    expect(await sessions(page)).toEqual(['louiselm://demo-1']);
    expect(await calculator(page)).toContain('  return left - right');
    await expect(grid).not.toContainText('test passed');
  }
  await page.locator('#reset-demo').click();
  await expect(title).toHaveText('Ask about the bug', { timeout: 45000 });
  expect(await sessions(page)).toEqual(['louiselm://demo-1']);
  await expect(grid).not.toContainText(marker);
  await audit(marker);
});

test('the Session picker keeps the switch keys until Tests opens, then Reset clears the permission', async ({ page }) => {
  await page.goto('/demo/?exercise=2');
  const grid = page.locator('#grid');
  const title = page.locator('#step-title');
  await sendShown(page);
  await expect(page.locator('#step-input')).toHaveText(':LouiselmReviewAssignments');
  await sendShown(page);
  await expect(title).toHaveText('Review both assignments');
  await page.keyboard.press('Shift+A');
  await expect(title).toHaveText('Switch to Fix');
  await sendShown(page);
  await expect(grid).toContainText('2. demo-2');
  await page.keyboard.press('ArrowDown');
  await page.keyboard.press('Enter');
  await expect(grid).toContainText(review);
  await page.keyboard.press('a');
  await expect(title).toContainText('Read the Fix report');
  for (const cancel of [true, false]) {
    await sendShown(page);
    await expect(grid).toContainText('3. demo-3');
    // Keep the picker open across two guide observations.
    await page.waitForTimeout(600);
    await expect(title).toContainText('Read the Fix report');
    if (cancel) {
      // The first Escape leaves Insert mode in the search field.
      await page.keyboard.press('Escape');
      await page.keyboard.press('Escape');
      await expect(grid).not.toContainText('3. demo-3');
      await expect(title).toContainText('Read the Fix report');
    }
  }
  await page.keyboard.press('ArrowDown');
  await page.keyboard.press('Enter');
  await expect(title).toHaveText('Review the test command');
  await expect(grid).toContainText('tests/calculator_spec.lua');
  await page.locator('#reset-demo').click();
  await expect(title).toHaveText('Ask about the bug', { timeout: 45000 });
  expect(await sessions(page)).toEqual(['louiselm://demo-1']);
  expect(await calculator(page)).toContain('  return left - right');
  await expect(grid).not.toContainText('test passed');
  await expect(grid).not.toContainText('Permission needed');
});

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
      const marker = profile === 'core' ? randomUUID() : null;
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
          Array(Math.abs(position - start)).fill(position < start ? (english ? 'Up' : '上方向键') : (english ? 'Down' : '下方向键'));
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
      await page.locator('#next-exercise').click();
      await expect(title).toHaveText(english ? 'Ask the Coordinator' : '请求 Coordinator 分工', { timeout: 45000 });
      await expect(page.locator('#profile-note')).toContainText(english ? 'shortened' : '中文翻译');
      await expect(page.locator('#step-progress')).toContainText(english ? 'Exercise 2' : '练习 2');
      expect(await sessions(page)).toEqual(['louiselm://demo-1']);
      expect(await calculator(page)).toEqual(original);
      expect(await transcript()).toContain('Coordinator');
      expect(await transcript()).not.toContain('left + right');
      expect(await page.evaluate(() => nvim.request('nvim_exec_lua', ['return {_VERSION, jit == nil}', []])))
        .toEqual(['Lua 5.1', true]);
      const request = await page.locator('#step-input').textContent();
      if (english) expect(request).toBe(coordinate);
      else expect(request).toContain('请使用 louiselm-sessions 技能');
      await submit(request);
      await expect(page.locator('#step-input')).toHaveText(':LouiselmReviewAssignments');
      await submit(':LouiselmReviewAssignments');
      await expect(title).toHaveText(english ? 'Review both assignments' : '审查两项分工');
      await expect(page.locator('#step-keys kbd')).toHaveText(['A', 'R', 'q']);
      const assignments = await transcript();
      expect(assignments).toContain(english ? 'Correct the addition bug in lua/calculator.lua only. […] Edit no other file, do not edit tests.' : '只修复 lua/calculator.lua');
      expect(assignments).toContain(english ? 'Do not edit anything. First read lua/calculator.lua and wait/poll (bounded, up to about 2 minutes) until the saved fix is present (M.add returns left + right) […] Do not rerun, retry until passing, or change any file.' : '不要重复运行');
      expect(assignments).toContain(english ? 'Shortened' : '删节');
      await expect(grid).toContainText(english ? 'any file.' : '任何文件。'.split('').join(' '));
      expect(await sessions(page)).toHaveLength(1);
      await page.keyboard.press('Shift+A');
      await expect(title).toHaveText(english ? 'Switch to Fix' : '切换到 Fix');
      expect(await sessions(page)).toEqual(['louiselm://demo-1', 'louiselm://demo-2', 'louiselm://demo-3']);
      expect(await calculator(page)).toEqual(original);
      await choose(':LouiselmSessionSwitch', 2, 'demo-2 · Fix');
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Review the edit from Fix' : '审查 Fix 的修改');
      await page.keyboard.press('a');
      await expect(title).toContainText(english ? 'Read the Fix report' : '阅读 Fix 的报告');
      expect(await calculator(page)).toEqual(fixed);
      expect(await transcript()).toContain(english ? '[…] changed `return left - right` to `return left + right` in `M.add`.' : '[…] 在 `M.add` 中将 `return left - right` 改为 `return left + right`。');
      await choose(':LouiselmSessionSwitch', 3, 'demo-3 · Tests', 2);
      await expect(grid).toContainText('tests/calculator_spec.lua');
      await expect(title).toHaveText(english ? 'Review the test command' : '审查测试命令');
      expect(await transcript()).toContain("nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua");
      await page.keyboard.press('q');
      await expect(grid).toContainText('Allow once');
      await page.keyboard.press('ArrowDown');
      await page.keyboard.press('Enter');
      await expect(title).toContainText(english ? 'Read the Tests report' : '阅读 Tests 的报告');
      expect(await transcript()).toContain(english ? '**Yes, the test passed on the saved fix.**' : '**是的，测试在已保存的修复上通过了。**');
      expect(await calculator(page)).toEqual(fixed);
      await expect(page.locator('#step-result')).toContainText(english ? 'wait ended' : '等待就结束了');
      await choose(':LouiselmSessionSwitch', 1, 'demo-1 · Coordinator', 3);
      await expect(title).toHaveText(english ? 'Ask for the final review' : '请求最终审查');
      await expect(page.locator('#step-focus')).toContainText(english ? 'one more message' : '又发送了一条消息');
      expect(await transcript()).toContain('OPENCODE_SESSION_ID');
      expect(await transcript()).not.toContain(english ? 'Independent review' : '独立审查');
      if (marker) {
        await page.locator('#type-action').click();
        await expect(grid).toBeFocused();
        await page.keyboard.type(marker);
        await page.keyboard.press('Enter');
        await expect(page.locator('#step-check')).toContainText(english ? 'Use the exact prompt' : '没有与这条消息对应');
        expect(await transcript()).not.toContain(english ? 'Independent review' : '独立审查');
        await expect(page.locator('#completion-panel')).toBeHidden();
      }
      await submit(english ? followup : '检查 calc-fix 和 calc-tests。阅读两份最终报告并审查结果。不要启动新的工作 Session。');
      await expect(page.locator('#completion-title')).toContainText(english ? 'reviewed both reports' : '已审查两份报告');
      expect(await transcript()).toContain(english ? 'Independent review confirms `lua/calculator.lua:4` is `return left + right` and the test assertion is unchanged.' : '独立审查确认 `lua/calculator.lua:4` 是 `return left + right`，测试断言没有变化。');
      await expect(page.locator('#completion-body')).toContainText(english ? 'once on the saved fix' : '运行了一次已有的测试');
      await expect(page.locator('#completion-body')).toContainText(english ? 'only read both reports and files' : '只阅读了两份报告和两个文件');
      await expect(page.locator('#completion-install-link')).toHaveAttribute('href', '/docs/onboarding/');
      await expect(page.locator('#next-exercise')).toBeHidden();
      expect(await sessions(page)).toHaveLength(3);
      const spec = await page.evaluate(() => nvim.request('nvim_call_function',
        ['readfile', ['/demo-project/tests/calculator_spec.lua', 'b']]));
      expect(spec.join('\n')).toBe(readFileSync('demo/sample/tests/calculator_spec.lua', 'utf8'));
      for (const [width, height] of desktopSizes) await checkLayout(page, width, height);
      expect(await page.evaluate(() => nvim.request('nvim_exec_lua', ['return package.loaded["snacks.util.spawn"] == nil', []]))).toBe(true);
      const paths = await audit(marker);
      expect(paths.includes('/demo/vendor-bundle.js')).toBe(profile === 'enhanced');
      await page.locator('#replay-other-profile').click();
      await expect(page.locator('#step-title')).toHaveText(english ? 'Ask about the bug' : '询问代码错误', { timeout: 45000 });
      expect(await calculator(page)).toEqual(original);
      expect(await transcript()).toContain('OpenCode/replay-1');
      expect(await transcript()).not.toContain('left + right');
      expect(await sessions(page)).toEqual(['louiselm://demo-1']);
    });

    for (const exercise of [1, 2]) {
      test(`${profile} / ${language}: guide ${exercise} fits at desktop sizes`, async ({ page }) => {
        const response = await page.goto(`/demo/?profile=${profile}&language=${language}&exercise=${exercise}`);
        expect(response.headers()['cross-origin-opener-policy']).toBe('same-origin');
        expect(response.headers()['cross-origin-embedder-policy']).toBe('require-corp');
        await page.waitForFunction(() => ['ready', 'failed'].includes(globalThis.__louiselmDemo?.phase), null, { timeout: 45000 });
        const state = await page.evaluate(() => globalThis.__louiselmDemo);
        expect(state.phase, state.error || 'demo startup').toBe('ready');
        expect(state.initialBuffer).toMatch(/^louiselm:\/\/demo-/);
        // Check preview separately. Only the journey above can prove completion.
        const length = exercise === 1 ? 7 : 9;
        const decisions = exercise === 1 ? [1, 3] : [2, 4, 6];
        for (let expected = 0; expected <= length; expected += 1) {
          const step = await page.evaluate(() => globalThis.__louiselmDemo.step);
          if (step !== expected) throw new Error(`Expected guide step ${expected}, got ${step}`);
          if (expected < length) {
            for (const field of ['focus', 'keys', 'result', 'check']) {
              await expect(page.locator(`#step-${field}`)).toHaveText(/\S/);
            }
            await expect(page.locator('#step-input')).toBeVisible({ visible: !decisions.includes(expected) });
          }
          for (const [width, height] of desktopSizes) {
            await test.step(`guide ${expected + 1}/${length + 1} at ${width}x${height}`, async () => {
              await checkLayout(page, width, height);
            });
          }
          if (expected < length) await page.locator('#skip-step').click();
        }
        await expect(page.locator('#completion-panel')).toBeVisible();
        await expect(page.locator('#completion-body')).toContainText(language === 'en' ? 'skipped' : '跳过');
        await expect(page.locator('#next-exercise')).toBeHidden();
      });
    }
  }
}
